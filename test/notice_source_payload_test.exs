defmodule Tightbeam.NoticeSourcePayloadTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    ConditionFacts,
    DB,
    Ledger,
    Model,
    NoticeBatcher,
    Org,
    Projection,
    Schema,
    Wakes
  }

  setup do
    db = :"notice_source_payload_#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "#{db}")
    prepared = Tightbeam.GuardRuntimeFixture.prepare!(base, "schema_shape_runtime.exs")

    db_opts = [
      path: Path.join(prepared.base, "state.db"),
      name: db,
      guard_inputs: [],
      payload_root: prepared.payload
    ]

    start_supervised!(Supervisor.child_spec({DB, db_opts}, id: db))
    on_exit(fn -> File.rm_rf!(base) end)
    :ok = Schema.ensure_all(db)
    %{db: db, db_opts: db_opts}
  end

  test "populated predecessor payloads move exactly onto their source and survive restart", %{
    db: db,
    db_opts: db_opts
  } do
    source =
      Wakes.schedule(db, %{
        session_key: "payload-recipient",
        origin: "user:owner",
        prompt: "original editable source",
        due_at: 0
      })

    predecessor!(db, db_opts)
    before = source_snapshot(db, source.wake_id)
    encoded = "[ {\"name\": \"original.png\", \"url\": \"attachment://original\"} ]"
    hash = :crypto.hash(:sha256, source.prompt) |> Base.encode16(case: :lower)

    assert {:ok, _} =
             DB.query(db, "INSERT INTO notice_batch_source_attachments VALUES (?1,?2)", [
               source.wake_id,
               encoded
             ])

    assert {:ok, _} =
             DB.query(db, "INSERT INTO staged_message_dedupes VALUES (?1,?2,?3,?4,?5,?6)", [
               "payload-recipient",
               "original-device",
               "original-client",
               source.wake_id,
               hash,
               source.created_at
             ])

    policy = [
      "notice-policy:" <> source.wake_id,
      source.wake_id,
      "role:original",
      "payload-recipient",
      "original",
      "original-private",
      "original-revision",
      123,
      0,
      source.created_at
    ]

    lane = [
      "role:original",
      "original-private",
      0,
      "original-revision",
      "original-lane",
      "user:owner",
      "original-cause",
      17
    ]

    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO notice_delivery_policies VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)",
               policy
             )

    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO notice_batching_lane_policies VALUES (?1,?2,?3,?4,?5,?6,?7,?8)",
               lane
             )

    assert :ok =
             DB.execute(db, """
             INSERT INTO notice_batches(batchId,recipientAddress,sessionKey,visibilityScope,policyRevision,state,dueAt,openedAt,sealedAt,deliveryToken,envelope,envelopeSha256,deliveredAt)
             VALUES('historical-batch','role:original','payload-recipient','original-private','original-revision','delivered',123,1,2,'original-token','original immutable envelope','original-hash',3);
             """)

    assert {:ok, _} =
             DB.query(
               db,
               """
               INSERT INTO notice_batch_members(rowid,memberId,batchId,sourceWakeId,policyRef,recipientAddress,visibilityScope,publicationSeq,policyRevision,senderPrincipal,cause,class,payload,renderedBytes,state,addedAt)
               VALUES(42,'historical-member','historical-batch',?1,?2,'role:original','original-private',7,'original-revision','user:owner','original-cause','fyi','historical raw payload',22,'included',17)
               """,
               [source.wake_id, hd(policy)]
             )

    assert {:ok, history_before} = DB.query(db, "SELECT rowid,* FROM notice_batch_members")
    assert {:ok, batch_columns} = DB.query(db, "PRAGMA table_info(notice_batches)")
    batch_columns = "rowid," <> Enum.map_join(batch_columns, ",", &Enum.at(&1, 1))
    batch_sql = "SELECT #{batch_columns} FROM notice_batches"
    assert {:ok, batch_before} = DB.query(db, batch_sql)

    assert :ok = Schema.ensure_all(db)
    assert source_snapshot(db, source.wake_id) == before
    assert {:ok, ^history_before} = DB.query(db, "SELECT rowid,* FROM notice_batch_members")
    assert {:ok, ^batch_before} = DB.query(db, batch_sql)

    assert {:ok, [["original-private", "role:original"]]} =
             DB.query(
               db,
               "SELECT sourceVisibilityScope,sourceAddress FROM wakes WHERE wakeId=?1",
               [source.wake_id]
             )

    assert {:ok, [[archived_policy]]} =
             DB.query(
               db,
               "SELECT detail FROM lifecycle_events WHERE kind='notice_source_policy_retired' AND subject=?1",
               [hd(policy)]
             )

    assert JSON.decode!(archived_policy) ==
             Map.new(
               Enum.zip(
                 ~w(policyRef sourceWakeId recipientAddress sessionKey targetRole visibilityScope policyRevision deadlineAt enabled createdAt),
                 policy
               )
             )

    assert {:ok, [[archived_lane]]} =
             DB.query(
               db,
               "SELECT detail FROM lifecycle_events WHERE kind='notice_lane_policy_retired' AND subject='original-lane'"
             )

    assert JSON.decode!(archived_lane) ==
             Map.new(
               Enum.zip(
                 ~w(recipientAddress visibilityScope enabled policyRevision policyRef selectedBy cause selectedAt),
                 lane
               )
             )

    assert {:ok, [[^encoded, identity]]} =
             DB.query(
               db,
               "SELECT sourceAttachments,sourceClientIdentity FROM wakes WHERE wakeId=?1",
               [source.wake_id]
             )

    assert JSON.decode!(identity) == %{
             "targetSessionKey" => "payload-recipient",
             "deviceId" => "original-device",
             "clientMessageId" => "original-client",
             "sourceWakeId" => source.wake_id,
             "payloadSha256" => hash,
             "createdAt" => source.created_at
           }

    assert {:ok, []} =
             DB.query(
               db,
               "SELECT name FROM sqlite_master WHERE name IN ('notice_batch_source_attachments','staged_message_dedupes','notice_delivery_policies','notice_batching_lane_policies')"
             )

    assert {:ok, [["decision-request-concise-ask-v1"]]} =
             DB.query(db, "SELECT shape FROM schema_stamp")

    assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")

    input = %{
      session_key: "payload-recipient",
      device_id: "original-device",
      client_message_id: "original-client",
      content: source.prompt,
      raw_content: source.prompt
    }

    assert {:ok, {:duplicate, %{wake_id: wake_id}}} =
             DB.transaction(db, &Projection.prompt_message_result_in_txn(&1, input))

    assert wake_id == source.wake_id

    assert {:ok, {:conflict, %{code: "client_message_conflict"}}} =
             DB.transaction(
               db,
               &Projection.prompt_message_result_in_txn(
                 &1,
                 Map.put(input, :raw_content, "changed")
               )
             )

    assert {:ok, attachments} =
             DB.transaction(db, &NoticeBatcher.delivery_attachments_in_txn(&1, source.wake_id))

    assert attachments == JSON.decode!(encoded)
    stop_supervised!(db)
    start_supervised!(Supervisor.child_spec({DB, db_opts}, id: db))
    assert :ok = Schema.ensure_all(db)

    assert {:ok, [[^encoded, ^identity]]} =
             DB.query(
               db,
               "SELECT sourceAttachments,sourceClientIdentity FROM wakes WHERE wakeId=?1",
               [source.wake_id]
             )

    assert source_snapshot(db, source.wake_id) == before
    assert {:ok, ^history_before} = DB.query(db, "SELECT rowid,* FROM notice_batch_members")
    assert {:ok, ^batch_before} = DB.query(db, batch_sql)

    assert {:ok, [[1], [1]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM lifecycle_events WHERE kind='notice_source_policy_retired' UNION ALL SELECT COUNT(*) FROM lifecycle_events WHERE kind='notice_lane_policy_retired'"
             )
  end

  for requested_scope <- ["actual-recipient", nil] do
    @legacy_requested_scope requested_scope
    test "recognized predecessor condition with scope #{inspect(@legacy_requested_scope)} upgrades without rewriting authored markers",
         %{db: db, db_opts: db_opts} do
      authored = "[woke: fact authored/marker-looking-prefix]\n\nkeep this authored text"

      condition =
        Wakes.schedule(db, %{
          session_key: "payload-recipient",
          origin: "user:owner",
          prompt: authored,
          due_at: 9_999_999_999_999,
          condition_kind: "queue-ready",
          condition_scope: @legacy_requested_scope
        })

      ordinary =
        Wakes.schedule(db, %{
          session_key: "payload-recipient",
          origin: "user:owner",
          prompt: "ordinary sibling",
          due_at: 0
        })

      predecessor!(db, db_opts)
      stamped = "[woke: fact queue-ready/actual-recipient]\n\n" <> authored

      assert {:ok, _} =
               DB.query(
                 db,
                 "UPDATE wakes SET prompt=?2,firedAt=17,firedBy='condition',recognitionEvidence=NULL WHERE wakeId=?1",
                 [condition.wake_id, stamped]
               )

      {:ok, columns} = DB.query(db, "PRAGMA table_info(wakes)")
      old_columns = Enum.map_join(columns, ",", &Enum.at(&1, 1))

      assert {:ok, sources_before} =
               DB.query(db, "SELECT #{old_columns} FROM wakes ORDER BY rowid")

      assert ExUnit.CaptureLog.capture_log(fn -> assert :ok = Schema.ensure_all(db) end) =~
               condition.wake_id

      assert {:ok, ^sources_before} =
               DB.query(db, "SELECT #{old_columns} FROM wakes ORDER BY rowid")

      assert %{
               state: "pending",
               prompt: ^stamped,
               recognition_evidence: nil,
               fired_by: "condition",
               fired_at: 17
             } = Wakes.get(db, condition.wake_id)

      assert Wakes.get(db, ordinary.wake_id).state == "pending"

      assert {:ok, [["decision-request-concise-ask-v1"]]} =
               DB.query(db, "SELECT shape FROM schema_stamp")

      assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM turns")
      assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
      stop_supervised!(db)
      start_supervised!(Supervisor.child_spec({DB, db_opts}, id: db))

      assert ExUnit.CaptureLog.capture_log(fn -> assert :ok = Schema.ensure_all(db) end) =~
               condition.wake_id

      assert {:ok, ^sources_before} =
               DB.query(db, "SELECT #{old_columns} FROM wakes ORDER BY rowid")
    end
  end

  for requested_scope <- ["actual-recipient", nil] do
    @carried_requested_scope requested_scope
    test "current stamp refuses preserved legacy recognition with scope #{inspect(@carried_requested_scope)} on persistent reopen",
         %{db: db, db_opts: db_opts} do
      authored = "[woke: fact authored/marker-looking-prefix]\n\nkeep this authored text"

      condition =
        Wakes.schedule(db, %{
          session_key: "payload-recipient",
          origin: "user:owner",
          prompt: authored,
          due_at: 9_999_999_999_999,
          condition_kind: "queue-ready",
          condition_scope: @carried_requested_scope
        })

      ordinary =
        Wakes.schedule(db, %{
          session_key: "payload-recipient",
          origin: "user:owner",
          prompt: "ordinary sibling",
          due_at: 0
        })

      # Model the exact preservation transition accepted by parent 8dbc: it
      # added source columns, copied the selected address/visibility, and retained
      # the legacy prompt, condition state and nil evidence at the current stamp.
      # No stamp is changed here; this is the actual current table layout.
      stamped = "[woke: fact queue-ready/actual-recipient]\n\n" <> authored

      assert {:ok, _} =
               DB.query(
                 db,
                 "UPDATE wakes SET prompt=?2,firedAt=17,firedBy='condition',recognitionEvidence=NULL WHERE wakeId=?1",
                 [condition.wake_id, stamped]
               )

      assert {:ok,
              [
                [nil, nil, "session:payload-recipient:recipient", "session:payload-recipient"]
              ]} =
               DB.query(
                 db,
                 "SELECT sourceClientIdentity,sourceAttachments,sourceVisibilityScope,sourceAddress FROM wakes WHERE wakeId=?1",
                 [condition.wake_id]
               )

      assert {:ok, [["decision-request-concise-ask-v1"]]} =
               DB.query(db, "SELECT shape FROM schema_stamp")

      before = current_storage_snapshot(db)

      assert ExUnit.CaptureLog.capture_log(fn -> assert :ok = Schema.ensure_all(db) end) =~
               condition.wake_id

      assert current_storage_snapshot(db) == before
      stop_supervised!(db)
      start_supervised!(Supervisor.child_spec({DB, db_opts}, id: db))

      assert ExUnit.CaptureLog.capture_log(fn -> assert :ok = Schema.ensure_all(db) end) =~
               condition.wake_id

      assert current_storage_snapshot(db) == before

      assert %{state: "pending", prompt: ^stamped, recognition_evidence: nil} =
               Wakes.get(db, condition.wake_id)

      assert Wakes.get(db, ordinary.wake_id).state == "pending"
      assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM turns")
      assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
    end
  end

  test "current stamp admits an actual recognized fact and preserves its scope on reopen", %{
    db: db,
    db_opts: db_opts
  } do
    assert {:ok, _} =
             DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('owner',0,1)")

    session =
      Org.create(db, %{
        session_key: "payload-recipient",
        display_name: "Payload recipient",
        owner_user_id: "owner",
        origin: "user:owner",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    assert {:appended, current} =
             Projection.append(db, %{
               session_key: session.session_key,
               role: "user",
               content: "already queued work"
             })

    assert {:ok, _} =
             Ledger.enqueue(db, %{
               session_key: session.session_key,
               message_id: current.id,
               origin: "user:owner",
               prompt: "already queued work"
             })

    authored = "[woke: fact authored/prefix]\n\nraw condition source"

    source =
      Wakes.schedule(db, %{
        session_key: "payload-recipient",
        origin: "user:owner",
        owner_user_id: "owner",
        prompt: authored,
        due_at: 9_999_999_999_999,
        condition_kind: "queue-ready",
        condition_scope: nil
      })

    scheduler =
      start_supervised!(
        {Wakes,
         db: db,
         name: :current_payload_condition_scheduler,
         tick_ms: 60_000,
         deliver: fn _ -> flunk("busy fixture recipient must not admit another turn") end}
      )

    fact =
      ConditionFacts.file(db, scheduler, %{
        kind: "queue-ready",
        scope: "actual-recipient",
        origin: "user:owner",
        owner_user_id: "owner"
      })

    assert fact.scope == "actual-recipient"

    assert %{state: "pending", fired_by: "condition", prompt: ^authored} =
             recognized = Wakes.get(db, source.wake_id)

    assert %{"condition_fact" => %{"kind" => "queue-ready", "scope" => "actual-recipient"}} =
             recognized.recognition_evidence

    before = current_storage_snapshot(db)
    assert :ok = Schema.ensure_all(db)
    assert current_storage_snapshot(db) == before
    stop_supervised!(Wakes)
    stop_supervised!(db)
    start_supervised!(Supervisor.child_spec({DB, db_opts}, id: db))
    assert :ok = Schema.ensure_all(db)
    assert current_storage_snapshot(db) == before

    assert {:ok, rendered} =
             DB.transaction(db, &Wakes.delivery_prompt_in_txn(&1, source.wake_id))

    assert rendered == "[woke: fact queue-ready/actual-recipient]\n\n" <> authored
    assert Wakes.get(db, source.wake_id) == recognized
  end

  test "unknown predecessor columns refuse without copying or dropping payload data", %{
    db: db,
    db_opts: db_opts
  } do
    source =
      Wakes.schedule(db, %{
        session_key: "payload-recipient",
        origin: "user:owner",
        prompt: "preserve on refusal",
        due_at: 0
      })

    predecessor!(db, db_opts)

    assert {:ok, _} =
             DB.query(db, "INSERT INTO notice_batch_source_attachments VALUES (?1,'[]')", [
               source.wake_id
             ])

    assert :ok = DB.execute(db, "ALTER TABLE staged_message_dedupes ADD COLUMN unrecognized TEXT")
    before = payload_snapshot(db)

    assert_raise Schema.ShapeError,
                 ~r/incompatible_notice_source_payload: malformed staged_message_dedupes/,
                 fn -> Schema.ensure_all(db) end

    assert payload_snapshot(db) == before

    assert {:ok, []} =
             DB.query(
               db,
               "SELECT name FROM pragma_table_info('wakes') WHERE name IN ('sourceAttachments','sourceClientIdentity')"
             )
  end

  test "a copy failure rolls back columns, index, tables and the predecessor stamp", %{
    db: db,
    db_opts: db_opts
  } do
    source =
      Wakes.schedule(db, %{
        session_key: "payload-recipient",
        origin: "user:owner",
        prompt: "preserve on failed copy",
        due_at: 0
      })

    predecessor!(db, db_opts)

    assert {:ok, _} =
             DB.query(db, "INSERT INTO notice_batch_source_attachments VALUES (?1,'[]')", [
               source.wake_id
             ])

    assert :ok =
             DB.execute(
               db,
               "CREATE TRIGGER refuse_payload_copy BEFORE UPDATE OF sourceAttachments ON wakes BEGIN SELECT RAISE(ABORT,'forced source payload copy failure'); END"
             )

    assert ExUnit.CaptureLog.capture_log(fn -> assert :ok = Schema.ensure_all(db) end) =~
             source.wake_id

    assert {:ok, [["[]"]]} =
             DB.query(
               db,
               "SELECT attachments FROM notice_batch_source_attachments_unresolved WHERE sourceWakeId=?1",
               [source.wake_id]
             )

    assert {:ok, [[nil]]} =
             DB.query(db, "SELECT sourceAttachments FROM wakes WHERE wakeId=?1", [source.wake_id])

    assert {:ok, [["decision-request-concise-ask-v1"]]} =
             DB.query(db, "SELECT shape FROM schema_stamp")

    assert :ok = Schema.ensure_all(db)
  end

  test "unresolved source migrations warn with the exception class and reason", %{
    db: db,
    db_opts: db_opts
  } do
    source =
      Wakes.schedule(db, %{
        session_key: "payload-recipient",
        origin: "user:owner",
        prompt: "legacy notice",
        due_at: 0
      })

    predecessor!(db, db_opts)
    secret = "fixture-secret-37d494"

    assert {:ok, _} =
             DB.query(db, "INSERT INTO staged_message_dedupes VALUES (?1,?2,?3,?4,?5,?6)", [
               "payload-recipient",
               "fixture-device",
               secret,
               source.wake_id,
               String.duplicate("0", 64),
               source.created_at
             ])

    assert {:ok, _} =
             DB.query(db, "INSERT INTO notice_batch_source_attachments VALUES (?1,?2)", [
               source.wake_id,
               JSON.encode!([%{name: secret}])
             ])

    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO notice_delivery_policies VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)",
               [
                 "fixture-policy",
                 source.wake_id,
                 "role:fixture",
                 "payload-recipient",
                 "fixture",
                 secret,
                 "fixture-revision",
                 123,
                 0,
                 source.created_at
               ]
             )

    assert :ok =
             DB.execute(db, """
             CREATE TRIGGER fixture_refuse_source_client BEFORE UPDATE OF sourceClientIdentity ON wakes
             BEGIN SELECT RAISE(ABORT, 'fixture client copy refused: #{secret}'); END;
             CREATE TRIGGER fixture_refuse_source_attachment BEFORE UPDATE OF sourceAttachments ON wakes
             BEGIN SELECT RAISE(ABORT, 'fixture attachment copy refused: #{secret}'); END;
             CREATE TRIGGER fixture_refuse_source_policy BEFORE UPDATE OF sourceVisibilityScope ON wakes
             BEGIN SELECT RAISE(ABORT, 'fixture policy copy refused: #{secret}'); END;
             """)

    log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = Schema.ensure_all(db) end)

    assert log =~ "client migration unresolved: Tightbeam.DB.Error: client identity copy failed"

    assert log =~
             "attachment migration unresolved: Tightbeam.DB.Error: attachment copy failed"

    assert log =~ "migration unresolved: Tightbeam.DB.Error: policy copy failed"
    refute log =~ secret
  end

  test "an optional delivery index failure keeps the exception class and reason in the warning",
       %{db: db} do
    assert :ok =
             DB.execute(db, """
             DROP INDEX notice_batch_members_source;
             CREATE TABLE notice_batch_members_source (secret TEXT);
             INSERT INTO notice_batch_members_source VALUES ('fixture-secret-f46f9f');
             """)

    log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = Schema.ensure_all(db) end)

    assert log =~
             "notice delivery index notice_batch_members_source was not built; continuing without it: MatchError"

    assert log =~ "MatchError: index creation failed"
    refute log =~ "fixture-secret-f46f9f"
  end

  test "orphan sidecars keep their missing-source warnings while a healthy source upgrades", %{
    db: db,
    db_opts: db_opts
  } do
    source =
      Wakes.schedule(db, %{
        session_key: "payload-recipient",
        origin: "user:owner",
        prompt: "healthy",
        due_at: 0
      })

    predecessor!(db, db_opts)
    :ok = DB.execute(db, "PRAGMA foreign_keys=OFF")

    {:ok, _} =
      DB.query(db, "INSERT INTO notice_batch_source_attachments VALUES ('missing-source','[]')")

    {:ok, _} =
      DB.query(db, "INSERT INTO notice_batch_source_attachments VALUES (?1,'[]')", [
        source.wake_id
      ])

    assert {:ok, _} =
             DB.query(db, "INSERT INTO staged_message_dedupes VALUES (?1,?2,?3,?4,?5,?6)", [
               "payload-recipient",
               "fixture-device",
               "fixture-client",
               "missing-source",
               String.duplicate("0", 64),
               source.created_at
             ])

    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO notice_delivery_policies VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)",
               [
                 "fixture-policy",
                 "missing-source",
                 "role:fixture",
                 "payload-recipient",
                 "fixture",
                 "private",
                 "fixture-revision",
                 123,
                 0,
                 source.created_at
               ]
             )

    :ok = DB.execute(db, "PRAGMA foreign_keys=ON")

    log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = Schema.ensure_all(db) end)

    assert log =~
             "missing-source client migration unresolved: Tightbeam.DB.Error: source_client_identity_already_bound_or_missing"

    assert log =~
             "missing-source attachment migration unresolved: RuntimeError: attachment source missing"

    assert log =~
             "fixture-policy source missing-source migration unresolved: RuntimeError: policy source missing"

    assert {:ok, [["missing-source"]]} =
             DB.query(db, "SELECT sourceWakeId FROM staged_message_dedupes_unresolved")

    assert {:ok, [["missing-source"]]} =
             DB.query(db, "SELECT sourceWakeId FROM notice_delivery_policies_unresolved")

    assert {:ok, [["missing-source", "[]"]]} =
             DB.query(db, "SELECT * FROM notice_batch_source_attachments_unresolved")

    assert {:ok, [["[]"]]} =
             DB.query(db, "SELECT sourceAttachments FROM wakes WHERE wakeId=?1", [source.wake_id])

    assert :ok = Schema.ensure_all(db)
  end

  defp predecessor!(db, db_opts) do
    # Preserve the authored source rows, but rebuild the entire synthetic database
    # from the original bootstrap, rather than relabeling current actor DDL.
    assert {:ok, columns} = DB.query(db, "PRAGMA table_info(wakes)")
    columns = ["rowid" | Enum.map(columns, &Enum.at(&1, 1))]
    assert {:ok, rows} = DB.query(db, "SELECT rowid,* FROM wakes ORDER BY rowid")
    sources = Enum.map(rows, &Map.new(Enum.zip(columns, &1)))

    stop_supervised!(db)
    start_supervised!(Supervisor.child_spec({DB, path: ":memory:", name: db}, id: db))

    # Captured from 6642ee9387627b7fac85da989039ffe42d425787 through
    # that revision's unmodified Schema.ensure_all/1 and canonical wrapper.
    Tightbeam.HistoricalSchemaFixture.load!(
      db,
      "notice_predecessor_6642ee93",
      "0261f23ea702c137171499269e58fba02345a4952abba8ec013f4957ce5f3e76"
    )

    assert {:ok, [["assignment-source-replacement-v1-019"]]} =
             DB.query(db, "SELECT shape FROM schema_stamp")

    assert {:ok, columns} = DB.query(db, "PRAGMA table_info(wakes)")
    columns = ["rowid" | Enum.map(columns, &Enum.at(&1, 1))]
    placeholders = Enum.map_join(columns, ",", fn _ -> "?" end)

    for source <- sources do
      assert {:ok, _} =
               DB.query(
                 db,
                 "INSERT INTO wakes (#{Enum.join(columns, ",")}) VALUES (#{placeholders})",
                 Enum.map(columns, &Map.fetch!(source, &1))
               )
    end

    # Admit the coherent historical database from disk before exercising upgrade.
    File.rm!(db_opts[:path])
    assert {:ok, _} = DB.query(db, "VACUUM INTO ?1", [db_opts[:path]])
    stop_supervised!(db)
    start_supervised!(Supervisor.child_spec({DB, db_opts}, id: db))
  end

  defp source_snapshot(db, id) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT wakeId,prompt,state,class,classElection,dueAt,createdAt,sessionKey,targetRole,creatorSessionKey FROM wakes WHERE wakeId=?1",
        [id]
      )

    rows
  end

  defp current_storage_snapshot(db) do
    for sql <- [
          "SELECT rowid,* FROM wakes ORDER BY rowid",
          "SELECT * FROM schema_stamp",
          "SELECT type,name,sql FROM sqlite_master ORDER BY type,name",
          "SELECT rowid,* FROM notice_batch_members ORDER BY rowid",
          "SELECT * FROM turns ORDER BY seq",
          "SELECT * FROM lifecycle_events ORDER BY id",
          "PRAGMA foreign_key_check"
        ] do
      assert {:ok, rows} = DB.query(db, sql)
      rows
    end
  end

  defp payload_snapshot(db) do
    for sql <- [
          "SELECT * FROM schema_stamp",
          "SELECT * FROM staged_message_dedupes",
          "SELECT * FROM notice_batch_source_attachments",
          "SELECT * FROM notice_delivery_policies",
          "SELECT * FROM notice_batching_lane_policies",
          "SELECT rowid,* FROM notice_batch_members",
          "SELECT * FROM lifecycle_events WHERE kind IN ('notice_source_policy_retired','notice_lane_policy_retired')",
          "SELECT type,name,sql FROM sqlite_master WHERE name IN ('staged_message_dedupes','notice_batch_source_attachments','notice_source_client_identity') ORDER BY name"
        ] do
      {:ok, rows} = DB.query(db, sql)
      rows
    end
  end
end
