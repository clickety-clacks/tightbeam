defmodule Tightbeam.ArtifactsTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model

  alias Tightbeam.{Artifacts, Assignments, DB, Gateway, Ledger, Org, Projection, WorkItems}

  setup do
    db = :"artifacts_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    # Normal artifact flows use the same complete schema as production boot.
    :ok = Tightbeam.Schema.ensure_all(db)

    parent = session(db, "parent", nil)
    child = session(db, "child", parent.session_key)
    seed_work_items(db)
    seed_running_turn(db, parent.session_key)
    seed_running_turn(db, child.session_key)

    %{db: db, parent: parent, child: child}
  end

  alias Tightbeam.StateResources

  # Artifact recording builds its row-commit transition after the commit.
  # Stored as data, the transition is built inside the commit and replays
  # under a later build; the closure row from the same site does not.
  test "an artifact record stopped after commit replays its transition under a later build",
       ctx do
    import ExUnit.CaptureLog
    alias Tightbeam.FollowUpReplay
    alias Tightbeam.Recognition.{RowCommitEffects, TransitionCodec}

    params = fn title -> %{kind: "report", title: title, origin_path: "lab1:/tmp/#{title}"} end
    {:ok, _} = DB.query(ctx.db, "DELETE FROM pending_recognition")

    FollowUpReplay.data_rows!(true)
    proxy = start_supervised!({FollowUpReplay.EffectRefusal, ctx.db}, id: :data_record)

    {%{artifact_id: data_id} = artifact, _log} =
      with_log(fn -> record(proxy, ctx.child.session_key, params.("data")) end)

    # The caller receives the artifact, as the closure returns it.
    assert artifact == Artifacts.get(ctx.db, data_id)
    assert [[2, payload, 0, 0]] = FollowUpReplay.pending(ctx.db)

    assert %{"kind" => "row-commit-effects", "source" => source, "facts" => facts} =
             JSON.decode!(payload)

    assert source == "artifact:#{data_id}"
    refute payload =~ "Elixir."
    principal = "session:#{ctx.child.session_key}"

    assert [
             %{
               verb: "artifact-record",
               domain: "artifact",
               row_id: ^data_id,
               owner_user_id: "flynn",
               principal: ^principal,
               bindings: %{artifact: %{artifactId: ^data_id, contentSha256: sha}},
               fields: %{present: %{old: false, new: true}}
             }
           ] = TransitionCodec.decode!(facts["transitions"])

    assert sha == artifact.content_sha256

    FollowUpReplay.data_rows!(false)
    closure_proxy = start_supervised!({FollowUpReplay.EffectRefusal, ctx.db}, id: :closure_record)

    {%{artifact_id: closure_id}, _log} =
      with_log(fn -> record(closure_proxy, ctx.child.session_key, params.("closure")) end)

    {:ok, [[closure_payload]]} =
      DB.query(ctx.db, "SELECT payload FROM pending_recognition WHERE version=1")

    md5 = Artifacts.module_info(:md5)

    assert {Artifacts, ^md5, callback, {:created, %{artifact_id: ^closure_id}}, [], false} =
             :erlang.binary_to_term(closure_payload)

    assert :erlang.fun_info(callback, :module) == {:module, Artifacts}

    FollowUpReplay.later_build!(
      Artifacts,
      FollowUpReplay.source_path("lib/tightbeam/artifacts.ex")
    )

    FollowUpReplay.later_build!(
      RowCommitEffects,
      FollowUpReplay.source_path("lib/tightbeam/recognition/row_commit_effects.ex")
    )

    capture_log(fn -> FollowUpReplay.retry_now(ctx.db) end)

    # The data row settled; the closure row is refused and still owed.
    assert [[1, ^closure_payload, attempts, 0]] = FollowUpReplay.pending(ctx.db)
    assert attempts >= 1
  end

  test "missing artifact title or origin path names the input shape", ctx do
    for params <- [
          %{kind: "report", origin_path: "lab1:/tmp/report"},
          %{kind: "report", title: "Report"}
        ] do
      assert %{code: "invalid_artifact_record_shape", message: message} =
               record(ctx.db, ctx.child.session_key, params)

      assert message =~ "title and originPath"
    end
  end

  @tag artifact_delta: true
  test "canonical artifact projection rejects missing floors while hidden detail stays silent",
       ctx do
    assert :ok = Tightbeam.Assignments.ensure_schema(ctx.db)

    row =
      record(ctx.db, ctx.child.session_key, %{
        kind: "report",
        title: "Private",
        origin_path: "lab1:/tmp/private"
      })

    owner = %{kind: "user", id: "flynn", is_admin: false}
    hidden = %{kind: "user", id: "outsider", is_admin: false}
    admin = %{kind: "user", id: "admin", is_admin: true}

    lookup = fn principal ->
      StateResources.query_artifact(ctx.db, %{key: row.artifact_id, principal: principal})
    end

    canonical = StateResources.artifact(lookup.(owner))
    assert StateResources.artifact(lookup.(admin)) == canonical
    assert lookup.(hidden) == nil
    assert Artifacts.get(ctx.db, row.artifact_id) == row
    refute Map.has_key?(row, :row_version)

    assert {:ok, _} =
             DB.query(ctx.db, "DELETE FROM artifact_version_floors WHERE artifactId=?1", [
               row.artifact_id
             ])

    assert lookup.(hidden) == nil

    assert_raise ArgumentError, "artifact rowVersion is projection_invalid", fn ->
      StateResources.artifact(lookup.(owner))
    end

    assert {:error, %ArgumentError{message: "artifact_projection_invalid: missing floor"}} =
             DB.transaction(ctx.db, &Artifacts.reserve_version_in_txn(&1, row.artifact_id))

    assert Artifacts.get(ctx.db, row.artifact_id) == row
    assert {:ok, []} = DB.query(ctx.db, "SELECT * FROM artifact_version_floors")
  end

  @tag artifact_delta: true
  test "matching artifact subscriptions deliver canonical ordered payloads", ctx do
    alias Tightbeam.Firehose.Hub
    start_supervised!({Hub, name: Hub})

    :ok =
      Hub.register(Hub, self(), %{
        mode: :subscribed,
        db: ctx.db,
        user_id: "outsider",
        is_admin: false
      })

    :ok =
      Hub.subscribe(Hub, self(), "artifact", %{
        "classes" => ["artifact."],
        "sessionKey" => ctx.child.session_key,
        "workItemId" => "wi_banana"
      })

    {config, workspace} = retirement_workspace(ctx)
    origin = Path.join(workspace, "result.md")
    File.write!(origin, "retained")

    row =
      record(ctx.db, ctx.child.session_key, %{
        kind: "report",
        title: "Filtered",
        origin_path: origin
      })

    assert_receive {:firehose_notice,
                    %{
                      "class" => "artifact.recorded",
                      "subscriptionId" => "artifact",
                      "payload" => recorded,
                      "refs" => recorded_refs
                    }}

    assert recorded_refs["artifactId"] == row.artifact_id
    assert recorded_refs["sessionKey"] == ctx.child.session_key

    recorded_canonical =
      StateResources.query_artifact(ctx.db, row.artifact_id)
      |> StateResources.artifact()

    assert recorded == recorded_canonical

    :ok =
      Hub.subscribe(Hub, self(), "wrong-work", %{
        "classes" => ["artifact."],
        "workItemId" => "wi_other"
      })

    :ok = Hub.delivered(Hub, self())
    assert %{status: "completed"} = cleanup_retired_workspace(ctx, config)
    refute File.exists?(workspace)
    assert_receive {:firehose_notice, %{"class" => "artifact.archived", "payload" => archived}}
    assert archived["rowVersion"] == 2
    assert File.read!(archived["home"]) == "retained"
    :ok = Hub.delivered(Hub, self())
    assert %{state: "released"} = Artifacts.release(ctx.db, row.artifact_id)

    assert_receive {:firehose_notice,
                    %{
                      "class" => "artifact.released",
                      "subscriptionId" => "artifact",
                      "payload" => payload,
                      "refs" => refs
                    }}

    assert refs["artifactId"] == row.artifact_id
    assert refs["sessionKey"] == ctx.child.session_key

    canonical =
      StateResources.query_artifact(ctx.db, row.artifact_id) |> StateResources.artifact()

    assert payload == canonical

    assert StateResources.encode_item("artifacts", payload) ==
             StateResources.encode_item("artifacts", canonical)

    assert payload["rowVersion"] == 3
    refute_receive {:firehose_notice, _}
    assert Hub.sequence(Hub, self()) == 3
  end

  @tag artifact_delta: true
  test "local archive captures its own snapshot before a later release", ctx do
    alias Tightbeam.Firehose.Hub
    start_supervised!({Hub, name: Hub})
    :ok = Hub.register(Hub, self(), %{mode: :all, db: ctx.db, user_id: "flynn", is_admin: false})
    {config, workspace} = retirement_workspace(ctx)
    report = Path.join(workspace, "report.md")
    File.write!(report, "retained")

    row =
      record(ctx.db, ctx.child.session_key, %{
        kind: "report",
        title: "Snapshot",
        origin_path: report
      })

    assert_receive {:firehose_notice, %{"class" => "artifact.recorded"}}
    # Keep creation in flight while both lifecycle commits complete.
    assert %{status: "completed"} = cleanup_retired_workspace(ctx, config)

    refute File.exists?(workspace)
    archived = StateResources.query_artifact(ctx.db, row.artifact_id) |> StateResources.artifact()
    assert archived["rowVersion"] == 2
    assert File.read!(archived["home"]) == "retained"
    assert Artifacts.release(ctx.db, row.artifact_id).state == "released"
    :ok = Hub.delivered(Hub, self())
    assert_receive {:firehose_notice, %{"class" => "artifact.archived", "payload" => ^archived}}
    :ok = Hub.delivered(Hub, self())
    assert_receive {:firehose_notice, %{"class" => "artifact.released", "payload" => released}}
    assert released["rowVersion"] == 3
    assert released["home"] == nil

    assert released ==
             StateResources.artifact(StateResources.query_artifact(ctx.db, row.artifact_id))

    :ok = Hub.delivered(Hub, self())
    assert Artifacts.release(ctx.db, row.artifact_id).state == "released"
    refute_receive {:firehose_notice, _}
  end

  @tag artifact_delta: true
  test "release contenders advance once despite a regressed clock and reject overflow", ctx do
    row =
      record(ctx.db, ctx.child.session_key, %{
        kind: "report",
        title: "Race",
        origin_path: "report.md"
      })

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE artifacts SET state='archived', home='/tmp/owned-fixture', updatedAt=9223372036854775806 WHERE artifactId=?1",
        [row.artifact_id]
      )

    tasks =
      Enum.map(1..2, fn _ -> Task.async(fn -> Artifacts.release(ctx.db, row.artifact_id) end) end)

    assert Enum.all?(Enum.map(tasks, &Task.await/1), &(&1.state == "released"))
    assert StateResources.query_artifact(ctx.db, row.artifact_id).row_version == 2

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE artifact_version_floors SET rowVersion=9223372036854775807 WHERE artifactId=?1",
        [row.artifact_id]
      )

    assert Artifacts.release(ctx.db, row.artifact_id).state == "released"

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE artifacts SET state='archived',home='/tmp/owned-fixture' WHERE artifactId=?1",
        [row.artifact_id]
      )

    before = Artifacts.get(ctx.db, row.artifact_id)

    assert_raise ArgumentError, "artifact_version_invalid_or_exhausted", fn ->
      Artifacts.release(ctx.db, row.artifact_id)
    end

    assert Artifacts.get(ctx.db, row.artifact_id) == before
  end

  @tag artifact_delta: true
  test "artifact floor and captured lifecycle notice advance independently of timestamp", ctx do
    alias Tightbeam.Firehose.Hub
    start_supervised!({Hub, name: Hub})
    :ok = Hub.register(Hub, self(), %{mode: :all, db: ctx.db, user_id: "flynn", is_admin: false})

    {config, workspace} = retirement_workspace(ctx)
    origin = Path.join(workspace, "result.md")
    File.write!(origin, "retained")

    row =
      record(ctx.db, ctx.child.session_key, %{
        kind: "report",
        title: "Floor",
        origin_path: origin
      })

    assert_receive {:firehose_notice, %{"class" => "artifact.recorded", "payload" => creation}}
    assert creation["rowVersion"] == 1
    :ok = Hub.delivered(Hub, self())
    refute Map.has_key?(row, :row_version)

    assert StateResources.artifact(StateResources.query_artifact(ctx.db, row.artifact_id)) ==
             creation

    assert %{status: "completed"} = cleanup_retired_workspace(ctx, config)
    refute File.exists?(workspace)
    assert_receive {:firehose_notice, %{"class" => "artifact.archived", "payload" => archived}}
    assert archived["rowVersion"] == 2
    assert File.read!(archived["home"]) == "retained"
    :ok = Hub.delivered(Hub, self())
    assert %{state: "released"} = Artifacts.release(ctx.db, row.artifact_id)

    assert_receive {:firehose_notice, %{"class" => "artifact.released", "payload" => released}}
    assert released["rowVersion"] == 3
    assert released["state"] == "released"
    assert released["home"] == nil

    assert StateResources.artifact(StateResources.query_artifact(ctx.db, row.artifact_id)) ==
             released

    before = Artifacts.get(ctx.db, row.artifact_id)
    assert Artifacts.release(ctx.db, row.artifact_id) == before
    assert StateResources.query_artifact(ctx.db, row.artifact_id).row_version == 3
    refute_receive {:firehose_notice, _}

    assert {:error, %RuntimeError{}} =
             DB.transaction(ctx.db, fn txn ->
               assert Artifacts.reserve_version_in_txn(txn, row.artifact_id) == 4
               raise "rollback"
             end)

    assert StateResources.query_artifact(ctx.db, row.artifact_id).row_version == 3
  end

  @tag artifact_delta: true
  test "supported retained-row migration uses creation plus one and isolates exhausted seeds",
       ctx do
    row =
      record(ctx.db, ctx.child.session_key, %{
        kind: "report",
        title: "Legacy",
        origin_path: "lab1:/tmp/legacy"
      })

    {:ok, _} =
      DB.query(ctx.db, "UPDATE artifacts SET createdAt=500, updatedAt=600 WHERE artifactId=?1", [
        row.artifact_id
      ])

    :ok = DB.execute(ctx.db, "DROP TABLE artifact_version_floors")
    assert {:ok, :ok} = DB.transaction(ctx.db, &Artifacts.migrate_version_floors_in_txn/1)
    assert StateResources.query_artifact(ctx.db, row.artifact_id).row_version == 501
    assert Artifacts.get(ctx.db, row.artifact_id).updated_at == 600
    :ok = DB.execute(ctx.db, "DROP TABLE artifact_version_floors")

    {:ok, _} =
      DB.query(ctx.db, "UPDATE artifacts SET createdAt=9223372036854775807 WHERE artifactId=?1", [
        row.artifact_id
      ])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, :ok} = DB.transaction(ctx.db, &Artifacts.migrate_version_floors_in_txn/1)
      end)

    assert log =~ row.artifact_id
    assert log =~ "artifact_version_seed_invalid"
    assert {:ok, []} = DB.query(ctx.db, "SELECT artifactId FROM artifact_version_floors")

    assert {:ok, [[9_223_372_036_854_775_807]]} =
             DB.query(ctx.db, "SELECT createdAt FROM artifacts WHERE artifactId=?1", [
               row.artifact_id
             ])
  end

  test "records pointer provenance and supports exact AND filters newest first", ctx do
    first =
      record(ctx.db, ctx.child.session_key, %{
        kind: "spec",
        title: "Banana spec",
        description: "Ratified",
        origin_path: "specs/banana.md",
        work_item_id: "wi_banana",
        content_sha256: "abc123"
      })

    second =
      record(ctx.db, ctx.child.session_key, %{
        kind: "report",
        title: "Banana report",
        origin_path: "reports/banana.md",
        work_item_id: "wi_banana"
      })

    third =
      record(ctx.db, ctx.parent.session_key, %{
        kind: "spec",
        title: "Other spec",
        origin_path: "other.md",
        work_item_id: "wi_other"
      })

    for {row, created_at} <- [{first, 1}, {second, 2}, {third, 3}] do
      {:ok, _} =
        DB.query(ctx.db, "UPDATE artifacts SET createdAt = ?2 WHERE artifactId = ?1", [
          row.artifact_id,
          created_at
        ])
    end

    first = Artifacts.get(ctx.db, first.artifact_id)
    second = Artifacts.get(ctx.db, second.artifact_id)
    third = Artifacts.get(ctx.db, third.artifact_id)

    assert first.artifact_id =~ ~r/^art_[0-9a-f]{8}$/
    assert first.created_by_session == ctx.child.session_key
    assert first.parent_session == ctx.parent.session_key
    assert first.recorded_message_id == "msg_child"
    assert first.recorded_turn_evidence == "session-concurrent"
    assert first.state == "in-workspace"
    assert first.home == nil
    assert first.origin_path == "specs/banana.md"
    assert first.content_sha256 == "abc123"

    assert Artifacts.get(ctx.db, first.artifact_id) == first

    assert Enum.map(Artifacts.list(ctx.db), & &1.artifact_id) == [
             third.artifact_id,
             second.artifact_id,
             first.artifact_id
           ]

    assert Enum.map(Artifacts.list(ctx.db, %{work_item_id: "wi_banana"}), & &1.artifact_id) ==
             [second.artifact_id, first.artifact_id]

    assert Enum.map(
             Artifacts.list(ctx.db, %{
               work_item_id: "wi_banana",
               session_key: ctx.child.session_key,
               kind: "spec"
             }),
             & &1.artifact_id
           ) == [first.artifact_id]
  end

  test "gateway verbs return rows, filtered lists, not-found, and the session-caller error",
       ctx do
    handlers = Gateway.handlers(%{db: ctx.db})

    call = %{
      principal: {:session, ctx.child.session_key},
      session_key: ctx.child.session_key,
      params: %{
        kind: "doc",
        title: "Guide",
        origin_path: "guide.md",
        work_item_id: "wi_banana"
      }
    }

    row = handlers["artifact-record"].(call)
    assert handlers["artifact-get"].(%{params: %{artifact_id: row.artifact_id}}) == row

    assert handlers["artifacts"].(%{
             params: %{session_key: ctx.child.session_key, kind: "doc"}
           }) == %{artifacts: [row]}

    assert handlers["artifact-get"].(%{params: %{artifact_id: "art_missing"}}) == %{
             code: "not_found"
           }

    assert handlers["artifact-record"].(%{
             principal: {:user, "flynn"},
             session_key: nil,
             params: call.params
           }) == %{
             code: "invalid",
             message: "artifact-record requires a session caller"
           }

    # The turn edge no longer gates the verb — clause 12's work-item edge, which
    # this ruling leaves open, is the only thing left that can refuse here.
    assert handlers["artifact-record"].(%{
             principal: {:session, ctx.child.session_key},
             session_key: ctx.child.session_key,
             params: Map.delete(call.params, :work_item_id)
           }) == %{
             code: "invalid",
             message: "artifact-record requires provenance edges"
           }

    # An absent work item is named as such, not leaked as a foreign-key MatchError,
    # and nothing is recorded.
    assert handlers["artifact-record"].(%{
             call
             | params: %{call.params | work_item_id: "wi_absent"}
           }) ==
             %{code: "unknown_work_item", message: "unknown work item: wi_absent"}

    assert Artifacts.list(ctx.db, %{session_key: ctx.child.session_key}) == [row]
  end

  test "schema is idempotent and enforces the closed kind/state sets", ctx do
    assert :ok = Artifacts.ensure_schema(ctx.db)

    assert {:ok, columns} = DB.query(ctx.db, "PRAGMA table_info(artifacts)")

    assert Enum.map(columns, &Enum.at(&1, 1)) == ~w(
             artifactId kind title description createdBySession createdByProcess workItemId producedByAssignmentId parentSession
             originPath contentSha256 recordedMessageId recordedTurnEvidence state home
             createdAt updatedAt originHost originWorkspace
           )

    # NULLABLE now, and paired with a closed evidence domain.
    assert Enum.find(columns, &(Enum.at(&1, 1) == "recordedMessageId")) |> Enum.at(3) == 0
    assert Enum.find(columns, &(Enum.at(&1, 1) == "recordedTurnEvidence")) |> Enum.at(3) == 1

    for class <- ~w(tool-call-observed session-concurrent none) do
      assert {:ok, _} =
               DB.query(
                 ctx.db,
                 """
                 INSERT INTO artifacts
                   (artifactId, kind, title, createdBySession, workItemId, originPath,
                    recordedMessageId, recordedTurnEvidence, state, createdAt, updatedAt)
                 VALUES (?1, 'other', 'Class', 'child', 'wi_banana', 'ok',
                         NULL, ?2, 'in-workspace', 1, 1)
                 """,
                 ["art_class_#{class}", class]
               )
    end

    assert {:error, _} =
             DB.query(
               ctx.db,
               """
               INSERT INTO artifacts
                 (artifactId, kind, title, createdBySession, workItemId, originPath,
                  recordedMessageId, recordedTurnEvidence, state, createdAt, updatedAt)
               VALUES ('art_badevidence', 'other', 'Bad', 'child', 'wi_banana', 'bad',
                       NULL, 'hook-proven', 'in-workspace', 1, 1)
               """
             )

    assert {:ok, foreign_keys} = DB.query(ctx.db, "PRAGMA foreign_key_list(artifacts)")

    assert MapSet.new(Enum.map(foreign_keys, fn row -> {Enum.at(row, 3), Enum.at(row, 2)} end)) ==
             MapSet.new([
               {"createdBySession", "sessions"},
               {"workItemId", "work_items"},
               {"producedByAssignmentId", "assignments"},
               {"parentSession", "sessions"},
               {"recordedMessageId", "messages"}
             ])

    assert {:error, _} =
             DB.query(
               ctx.db,
               """
               INSERT INTO artifacts
                 (artifactId, kind, title, createdBySession, workItemId, originPath,
                  recordedMessageId, state, createdAt, updatedAt)
               VALUES ('art_badkind', 'video', 'Bad', 'child', 'wi_banana', 'bad',
                       'msg_child', 'in-workspace', 1, 1)
               """
             )

    assert {:error, _} =
             DB.query(
               ctx.db,
               """
               INSERT INTO artifacts
                 (artifactId, kind, title, createdBySession, workItemId, originPath,
                  recordedMessageId, state, createdAt, updatedAt)
               VALUES ('art_badstate', 'other', 'Bad', 'child', 'wi_banana', 'bad',
                       'msg_child', 'lost', 1, 1)
               """
             )

    for {artifact_id, work_item_id, message_id} <- [
          {"art_badwork", "wi_missing", "msg_child"},
          {"art_badmessage", "wi_banana", "msg_missing"}
        ] do
      assert {:error, _} =
               DB.query(
                 ctx.db,
                 """
                 INSERT INTO artifacts
                   (artifactId, kind, title, createdBySession, workItemId, originPath,
                    recordedMessageId, state, createdAt, updatedAt)
                 VALUES (?1, 'other', 'Bad', 'child', ?2, 'bad', ?3, 'in-workspace', 1, 1)
                 """,
                 [artifact_id, work_item_id, message_id]
               )
    end

    assert {:error, _} =
             DB.query(
               ctx.db,
               """
               INSERT INTO artifacts
                 (artifactId, kind, title, createdBySession, workItemId, originPath,
                  recordedMessageId, state, home, createdAt, updatedAt)
               VALUES ('art_released_home', 'other', 'Bad', 'child', 'wi_banana', 'bad',
                       'msg_child', 'released', '/claimed/home', 1, 1)
               """
             )
  end

  defp retirement_workspace(ctx) do
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})
    base = Path.join(System.tmp_dir!(), "artifact-al-#{System.unique_integer([:positive])}")
    key = ctx.child.session_key
    host = Tightbeam.Placement.local_host_name()

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE sessions SET host=?2 WHERE sessionKey=?1", [key, host])

    config = %{
      db: ctx.db,
      base_dir: base,
      workspace_archive_reserve_bytes: 0,
      workspace_archive_reserve_percent: 0,
      workspace_cleanup_runner: &Tightbeam.WorkspaceCleanup.system_runner/3
    }

    workspace = Tightbeam.Placement.workdir_path(config, Org.get(ctx.db, key))
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(base) end)

    {config, workspace}
  end

  defp cleanup_retired_workspace(ctx, config) do
    key = ctx.child.session_key

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [key])

    Tightbeam.WorkspaceCleanup.process_session(config, ctx.db, key)
  end

  # No `recorded_message_id`: the caller cannot supply one, so the fixture cannot
  # either. The edge these rows carry comes from the running turn `setup` started
  # for the session, which is what a real record has to go through.
  defp record(db, session_key, params) do
    Artifacts.record(db, %{
      principal: {:session, session_key},
      session_key: session_key,
      params: Map.put_new(params, :work_item_id, "wi_banana")
    })
  end

  defp seed_work_items(db) do
    for id <- ~w(wi_banana wi_other) do
      {:ok, _} =
        DB.query(
          db,
          """
          INSERT INTO work_items
            (id, title, ownerUserId, createdByUser, createdBySession, createdAt)
          VALUES (?1, ?1, 'flynn', 'flynn', NULL, 1)
          """,
          [id]
        )
    end
  end

  defp seed_message(db, session_key) do
    {:ok, _} =
      DB.query(
        db,
        """
        INSERT INTO messages
          (id, sessionKey, role, content, timestamp, llmVisibleMessageId)
        VALUES (?1, ?2, 'assistant', 'artifact-record', 1, ?1)
        """,
        ["msg_#{session_key}", session_key]
      )
  end

  # A record's turn edge is now derived, so a session that is supposed to end up
  # with one needs a turn actually running — `session-concurrent`, the class an
  # unobserved record gets.
  defp seed_running_turn(db, session_key) do
    seed_message(db, session_key)

    {:ok, _seq} =
      Ledger.enqueue(db, %{
        session_key: session_key,
        message_id: "msg_#{session_key}",
        origin: "user:flynn",
        prompt: "record the artifact"
      })

    {:ok, _turn} = Ledger.claim_next(db, session_key, "owner")
    :ok
  end

  defp session(db, key, spawned_by) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: "flynn",
      origin: "user:flynn",
      spawned_by: spawned_by,
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })
  end
end
