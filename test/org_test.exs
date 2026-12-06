defmodule Tightbeam.OrgTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model

  doctest Tightbeam.Org

  alias Tightbeam.{DB, NoticeBatcher, Org, Roles, Wakes}

  defmodule RetirementReader do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts), do: {:ok, opts}

    @impl true
    def handle_call(
          {:query, "SELECT cliToken" <> _, _params},
          _from,
          %{fail_read?: true} = state
        ),
        do: {:reply, {:error, %DB.Error{message: "session reader unavailable"}}, state}

    def handle_call({:transaction_then, _, _, _} = request, _from, state) do
      result = GenServer.call(state.db, request, :infinity)
      {:reply, result, %{state | fail_read?: true}}
    end

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request, :infinity), state}
  end

  setup do
    name = :"db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: name})
    :ok = Tightbeam.Schema.ensure_all(name)
    %{db: name}
  end

  defp base(overrides \\ %{}) do
    Map.merge(
      %{
        display_name: "Main",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      },
      overrides
    )
  end

  test "create persists provenance, wire metadata, and boolean flags", %{db: db} do
    key = Org.personal_session_key("carla")

    session =
      Org.create(db, base(%{session_key: key, kind: "main", is_built_in: true, adopted: true}))

    assert session.session_key == "agent:main:clawline:carla:main"

    assert %{
             archetype: "default",
             identity_name: "default",
             overrides: nil,
             host: "testhost",
             provider: "anthropic",
             state: "active",
             is_built_in: true,
             adopted: true
           } = session

    assert Org.get(db, key).display_name == "Main"

    {:ok, rows} =
      DB.query(db, "SELECT isBuiltIn, adopted, state FROM sessions WHERE sessionKey = ?1", [key])

    assert rows == [[1, 1, "active"]]
  end

  test "overrides and derived identity names round-trip and active reconstruction ignores retired rows",
       %{
         db: db
       } do
    overrides = %{"skills_add" => ["review"], "guidance_extra" => "Be concise."}

    session =
      Org.create(
        db,
        base(%{
          session_key: "overridden",
          overrides: overrides,
          identity_name: "default--0123456789abcdef"
        })
      )

    assert session.overrides == overrides
    assert session.identity_name == "default--0123456789abcdef"
    assert Org.active_by_identity_name(db, session.identity_name).session_key == "overridden"

    {:ok, [[stored]]} =
      DB.query(db, "SELECT overrides FROM sessions WHERE sessionKey = 'overridden'")

    assert JSON.decode!(stored) == overrides

    updated = Org.set_identity(db, "overridden", nil, "default")
    assert updated.overrides == nil
    assert updated.identity_name == "default"
    refute Org.identity_name_exists?(db, "default--0123456789abcdef")

    retired =
      Org.create(
        db,
        base(%{
          session_key: "retired-id",
          display_name: "Retired identity",
          identity_name: "default--fedcba9876543210"
        })
      )
      |> then(&Org.retire(db, &1.session_key, "user:carla", 1_000))

    assert retired.state == "retired"
    assert Org.active_by_identity_name(db, retired.identity_name) == nil
    assert Org.identity_name_exists?(db, retired.identity_name)
  end

  test "custom keys use the TypeScript s_ suffix format", %{db: db} do
    session = Org.create(db, base())
    assert session.session_key =~ ~r/^agent:main:clawline:carla:main s_[0-9a-f]{8}$/
  end

  test "organization settings put and get through the KV seam", %{db: db} do
    assert Org.get_setting(db, "default-archetype") == nil
    assert :ok = Org.put_setting(db, "default-archetype", "coder")
    assert Org.get_setting(db, "default-archetype") == "coder"

    assert :ok = Org.put_setting(db, "default-archetype", "reviewer")
    assert Org.get_setting(db, "default-archetype") == "reviewer"

    assert {:ok, [["default-archetype", "reviewer", updated_at]]} =
             DB.query(
               db,
               "SELECT key, value, updatedAt FROM org_settings WHERE key = 'default-archetype'"
             )

    assert is_integer(updated_at)
  end

  test "session CLI tokens are unique, active-only, and indexed", %{db: db} do
    first = Org.create(db, base(%{session_key: "token-1", display_name: "First token session"}))
    second = Org.create(db, base(%{session_key: "token-2", display_name: "Second token session"}))

    assert first.cli_token =~ ~r/^tbs_[A-Za-z0-9_-]{32}$/
    assert second.cli_token =~ ~r/^tbs_[A-Za-z0-9_-]{32}$/
    refute first.cli_token == second.cli_token
    assert Org.by_cli_token(db, first.cli_token).session_key == first.session_key
    assert Org.by_cli_token(db, "tbs_unknown") == nil

    Org.retire(db, first.session_key, "user:carla", 1_000)
    assert Org.by_cli_token(db, first.cli_token) == nil

    {:ok, [[index_sql]]} =
      DB.query(
        db,
        "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'sessions_cli_token'"
      )

    assert index_sql =~ "UNIQUE INDEX"
  end

  test "list scopes active sessions by owner unless admin and preserves ordering", %{db: db} do
    Org.create(db, base(%{session_key: "k2", display_name: "Session two", order_index: 2}))
    Org.create(db, base(%{session_key: "k1", display_name: "Session one", order_index: 1}))

    Org.create(
      db,
      base(%{
        session_key: "other-owner-session",
        display_name: "Other owner",
        owner_user_id: "other-owner",
        origin: "user:other-owner"
      })
    )

    assert Enum.map(Org.list_for_user(db, "carla", false), & &1.session_key) == ["k1", "k2"]
    assert length(Org.list_for_user(db, "carla", true)) == 3

    retired = Org.retire(db, "k1", "user:carla", 1_000)
    assert retired.state == "retired"
    assert Enum.map(Org.list_for_user(db, "carla", false), & &1.session_key) == ["k2"]

    {:ok, [["retired"]]} = DB.query(db, "SELECT state FROM sessions WHERE sessionKey = 'k1'")
  end

  test "retirement readdresses direct notices and stores role replacements as ordinary addresses",
       %{db: db} do
    main_key = Org.personal_session_key("carla")
    Org.create(db, base(%{session_key: main_key, kind: "main", is_built_in: true}))
    Org.create(db, base(%{session_key: "retiring", display_name: "Retiring"}))
    Roles.create!(db, "reviewer", "carla", "retiring")

    direct =
      Wakes.schedule(db, %{
        session_key: "retiring",
        origin: "user:carla",
        prompt: "direct",
        due_at: 9_000
      })

    role =
      Wakes.schedule(db, %{
        session_key: "retiring",
        target_role: "reviewer",
        origin: "user:carla",
        prompt: "role",
        due_at: 9_001
      })

    ungated =
      Wakes.schedule(db, %{
        session_key: "retiring",
        origin: "user:carla",
        prompt: "ungated",
        due_at: 9_002,
        target_gate: 0
      })

    encoded_attachments = "[ {\"name\": \"retained.png\", \"url\": \"attachment://original\"} ]"

    identity = %{
      "targetSessionKey" => "retiring",
      "deviceId" => "original-device",
      "clientMessageId" => "original-client",
      "sourceWakeId" => role.wake_id,
      "payloadSha256" => Base.encode16(:crypto.hash(:sha256, role.prompt), case: :lower),
      "createdAt" => role.created_at
    }

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE wakes SET sourceAttachments=?2,sourceClientIdentity=?3 WHERE wakeId=?1",
               [role.wake_id, encoded_attachments, JSON.encode!(identity)]
             )

    assert {:ok, [[address, scope]]} =
             DB.query(
               db,
               "SELECT sourceAddress,sourceVisibilityScope FROM wakes WHERE wakeId=?1",
               [role.wake_id]
             )

    assert %{state: "retired"} = Org.retire(db, "retiring", "user:carla", 1_000)

    for wake <- [direct, ungated] do
      assert %{
               state: "pending",
               session_key: ^main_key,
               target_gate: 1,
               target_role: nil,
               reresolve: nil
             } = Wakes.get(db, wake.wake_id)

      assert {:ok, [[0]]} =
               DB.query(db, "SELECT count(*) FROM wake_cancellations WHERE wakeId=?1", [
                 wake.wake_id
               ])
    end

    assert %{state: "canceled"} = Wakes.get(db, role.wake_id)

    assert %{
             requester: "tightbeam:retirement",
             reason: "target_retired",
             outcome: "replacement",
             replacement_wake_id: replacement_wake_id
           } = cancellation(db, role.wake_id)

    assert %{
             state: "pending",
             session_key: ^main_key,
             target_role: nil,
             reresolve: nil,
             prompt: "role",
             due_at: 9_001
           } = Wakes.get(db, replacement_wake_id)

    assert {:ok, [[^encoded_attachments, ^address, ^scope, nil]]} =
             DB.query(
               db,
               "SELECT sourceAttachments,sourceAddress,sourceVisibilityScope,sourceClientIdentity FROM wakes WHERE wakeId=?1",
               [replacement_wake_id]
             )

    assert {:ok, [[^encoded_attachments, original_identity]]} =
             DB.query(
               db,
               "SELECT sourceAttachments,sourceClientIdentity FROM wakes WHERE wakeId=?1",
               [role.wake_id]
             )

    assert JSON.decode!(original_identity) == identity

    assert {:ok, [[role_id]]} =
             DB.query(
               db,
               "SELECT wakeId FROM wakes WHERE json_extract(sourceClientIdentity,'$.clientMessageId')='original-client'"
             )

    assert role_id == role.wake_id

    assert {:ok, retained} =
             DB.transaction(
               db,
               &NoticeBatcher.delivery_attachments_in_txn(&1, replacement_wake_id)
             )

    assert retained == JSON.decode!(encoded_attachments)

    {:ok, [[wake_count]]} = DB.query(db, "SELECT count(*) FROM wakes")
    {:ok, [[cancellation_count]]} = DB.query(db, "SELECT count(*) FROM wake_cancellations")

    assert %{state: "retired"} = Org.retire(db, "retiring", "user:carla", 1_000)
    assert {:ok, [[^wake_count]]} = DB.query(db, "SELECT count(*) FROM wakes")

    assert {:ok, [[^cancellation_count]]} =
             DB.query(db, "SELECT count(*) FROM wake_cancellations")
  end

  test "retirement before readiness preserves one delivery path on the replacement", %{
    db: db
  } do
    main_key = Org.personal_session_key("carla")
    ensure_legacy_main(db)
    Org.create(db, base(%{session_key: "retiring", display_name: "Retiring"}))
    Roles.create!(db, "reviewer", "carla", "retiring")
    start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})

    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO turns(seq,sessionKey,messageId,origin,prompt,status,createdAt,startedAt) VALUES (1,?1,'busy-main','user:carla','active turn','running',1,1)",
               [main_key]
             )

    original =
      Wakes.schedule(db, %{
        session_key: "retiring",
        target_role: "reviewer",
        origin: "process:tightbeam",
        creator_session_key: "agent:sender",
        prompt: "selected source survives retirement",
        due_at: 0,
        class: "fyi"
      })

    assert {:deferred, %{code: "recipient_readiness_required"}} =
             NoticeBatcher.enqueue_or_recover(
               db,
               original.wake_id,
               NoticeBatcher.policy_ref(original.wake_id)
             )

    assert original.delivery_rule == NoticeBatcher.rule()
    assert NoticeBatcher.source_refs(db, original.wake_id) == []
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM notice_batches")

    assert %{state: "retired"} = Org.retire(db, "retiring", "user:carla", 1_000)

    assert %{
             requester: "tightbeam:retirement",
             reason: "target_retired",
             source_kind: "session_transition",
             source_id: "retiring",
             outcome: "replacement",
             replacement_wake_id: replacement_wake_id
           } = cancellation(db, original.wake_id)

    assert %{state: "canceled", prompt: original_prompt} = Wakes.get(db, original.wake_id)
    assert original_prompt == original.prompt
    replacement = Wakes.get(db, replacement_wake_id)
    assert replacement.state == "pending"
    assert replacement.session_key == main_key
    assert replacement.target_role == nil
    assert replacement.reresolve == nil
    assert replacement.prompt == original.prompt
    assert replacement.origin == original.origin
    assert replacement.creator_session_key == original.creator_session_key
    assert replacement.delivery_rule == NoticeBatcher.rule()
    assert replacement.due_at == original.due_at
    assert NoticeBatcher.source_refs(db, original.wake_id) == []
    assert NoticeBatcher.source_refs(db, replacement_wake_id) == []

    # The replacement is still its own editable source while Main is busy.
    assert NoticeBatcher.recover(db) == []
    assert Wakes.get(db, replacement_wake_id).state == "pending"
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM notice_batches")
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM turns")

    assert {:ok, _} =
             DB.query(db, "UPDATE turns SET status='delivered',endedAt=2 WHERE seq=1")

    assert [carrier_id] = Wakes.materialize_digests(db)
    assert Enum.map(Wakes.digest_members(db, carrier_id), & &1.wake_id) == [replacement_wake_id]
    assert Wakes.get(db, carrier_id).state == "fired"
    assert Wakes.get(db, replacement_wake_id).state == "fired"
    assert Wakes.get(db, original.wake_id).state == "canceled"

    assert [%{member_state: "included", delivery_wake_id: ^carrier_id, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(db, replacement_wake_id)

    assert NoticeBatcher.source_refs(db, original.wake_id) == []

    assert {:ok, [[^main_key, "queued", delivered_prompt]]} =
             DB.query(db, "SELECT sessionKey,status,prompt FROM turns WHERE wakeId=?1", [
               carrier_id
             ])

    assert delivered_prompt =~ original.prompt
    assert Wakes.materialize_digests(db) == []
    assert NoticeBatcher.recover(db) == []

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE digest=1 AND wakeId=?1", [carrier_id])

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM turns WHERE wakeId=?1", [carrier_id])
  end

  test "retirement preserves sealed historical bytes but regroups an unclaimed source", %{
    db: db
  } do
    main_key = Org.personal_session_key("carla")
    ensure_legacy_main(db)
    Org.create(db, base(%{session_key: "retiring", display_name: "Retiring"}))
    Roles.create!(db, "reviewer", "carla", "retiring")
    start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})

    original =
      Wakes.schedule(db, %{
        session_key: "retiring",
        target_role: "reviewer",
        origin: "process:tightbeam",
        creator_session_key: "agent:sender",
        prompt: "historical sealed retirement source",
        due_at: 0,
        class: "fyi"
      })

    assert {:ok, [[address, scope]]} =
             DB.query(
               db,
               "SELECT sourceAddress,sourceVisibilityScope FROM wakes WHERE wakeId=?1",
               [
                 original.wake_id
               ]
             )

    # Captured predecessor transport is historical input, not normal seal/arm admission.
    batch_id = "historical-sealed:" <> original.wake_id
    envelope = "historical sealed bytes\n" <> original.prompt
    envelope_sha256 = Base.encode16(:crypto.hash(:sha256, envelope), case: :lower)

    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO notice_batches(batchId,recipientAddress,sessionKey,targetRole,visibilityScope,
                 policyRevision,state,dueAt,openedAt,sealedAt,releaseCause,deliveryToken,envelope,
                 envelopeSha256,memberCount,renderedBytes)
               VALUES(?1,?2,'retiring','reviewer',?3,'captured-predecessor','sealed',0,1,1,'idle',?4,?5,?6,1,?7)
               """,
               [
                 batch_id,
                 address,
                 scope,
                 "historical-token:" <> original.wake_id,
                 envelope,
                 envelope_sha256,
                 byte_size(envelope)
               ]
             )

    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO notice_batch_members(memberId,batchId,sourceWakeId,policyRef,recipientAddress,
                 visibilityScope,publicationSeq,policyRevision,senderPrincipal,cause,class,payload,
                 renderedBytes,state,addedAt)
               VALUES(?1,?2,?3,?4,?5,?6,1,'captured-predecessor',?7,'wake','fyi',?8,?9,'included',1)
               """,
               [
                 "historical-member:" <> original.wake_id,
                 batch_id,
                 original.wake_id,
                 NoticeBatcher.policy_ref(original.wake_id),
                 address,
                 scope,
                 original.origin,
                 original.prompt,
                 byte_size(original.prompt)
               ]
             )

    sealed = NoticeBatcher.batch(db, batch_id)
    assert sealed.state == "sealed"
    assert sealed.envelope == envelope
    assert sealed.envelope_sha256 == envelope_sha256
    assert sealed.delivery_wake_id == nil
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM turns")

    assert %{state: "retired"} = Org.retire(db, "retiring", "user:carla", 1_000)

    assert %{
             requester: "tightbeam:retirement",
             reason: "target_retired",
             source_kind: "session_transition",
             source_id: "retiring",
             outcome: "replacement",
             replacement_wake_id: replacement_id
           } = cancellation(db, original.wake_id)

    replacement = Wakes.get(db, replacement_id)
    assert replacement.state == "pending"
    assert replacement.session_key == main_key
    assert replacement.target_role == nil
    assert replacement.reresolve == nil
    assert replacement.prompt == original.prompt
    assert replacement.origin == original.origin
    assert replacement.creator_session_key == original.creator_session_key
    assert replacement.due_at == original.due_at
    assert replacement.delivery_rule == original.delivery_rule
    assert NoticeBatcher.source_refs(db, replacement_id) == []
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM turns")

    [carrier_id] = NoticeBatcher.recover(db)
    historical = NoticeBatcher.batch(db, batch_id)
    assert historical.state == "canceled"
    assert historical.envelope == sealed.envelope
    assert historical.envelope_sha256 == sealed.envelope_sha256
    assert historical.delivery_token == sealed.delivery_token
    assert historical.sealed_at == sealed.sealed_at
    assert historical.delivery_wake_id == nil

    assert [%{member_state: "canceled", batch_id: ^batch_id, batch_state: "canceled"}] =
             NoticeBatcher.source_refs(db, original.wake_id)

    assert Enum.map(NoticeBatcher.members(db, batch_id), & &1.payload) == [original.prompt]
    assert Wakes.get(db, original.wake_id).state == "canceled"
    assert Wakes.get(db, original.wake_id).prompt == original.prompt
    assert Wakes.get(db, replacement_id).state == "fired"
    assert Enum.map(Wakes.digest_members(db, carrier_id), & &1.wake_id) == [replacement_id]

    assert [%{member_state: "included", delivery_wake_id: ^carrier_id, batch_state: "delivered"}] =
             NoticeBatcher.source_refs(db, replacement_id)

    assert {:ok, [[^main_key, "queued", actual_prompt]]} =
             DB.query(db, "SELECT sessionKey,status,prompt FROM turns WHERE wakeId=?1", [
               carrier_id
             ])

    assert actual_prompt =~ original.prompt
    assert NoticeBatcher.recover(db) == []
    assert Wakes.materialize_digests(db) == []
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM turns")
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM wakes WHERE digest=1")
    assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
  end

  @tag :tmp_dir
  test "retirement preserves admitted history and the ordered pending queue across restart", %{
    tmp_dir: tmp
  } do
    # This small ordinary queue checks our admission/retirement durability only.
    # Codex: 1,048,576 combined text scalars, including Tightbeam wrappers.
    # Pinned Claude has no evidenced fixed ACP prompt cap; coalesce the ready queue.
    prepared = Tightbeam.GuardRuntimeFixture.prepare!(tmp, "notice_batcher_runtime.exs")

    db_opts = [
      path: Path.join(prepared.base, "state.db"),
      name: nil,
      payload_root: prepared.payload,
      guard_inputs: []
    ]

    db = start_supervised!({DB, db_opts}, id: :retirement_history_db)
    assert :ok = Tightbeam.Schema.ensure_all(db)
    assert :ok = DB.assert_base_admitted!(db, prepared.base)
    owner_marker = File.read!(Path.join(prepared.base, "build-owner.json"))

    %{original: original, running: running} =
      selected_retirement_source(db, "admitted retirement first")

    second = retirement_source(db, "admitted retirement second")
    assert enqueue_ready_source!(db, second) == second
    admitted_by_id = Map.new([original, second], &{&1.wake_id, &1})

    assert {:ok, admitted_order} =
             DB.query(
               db,
               "SELECT wakeId FROM wakes WHERE state='pending' AND sessionKey='retiring' AND consumer='prompt' AND digest=0 ORDER BY createdAt,rowid"
             )

    admitted = Enum.map(admitted_order, fn [id] -> Map.fetch!(admitted_by_id, id) end)
    assert length(admitted) == map_size(admitted_by_id)
    finish_retirement_turn!(db, running, admitted)
    history = admit_retirement_sources!(db, "retiring", admitted)
    assert history.batch.release_cause == "turn-boundary"

    main_key = Org.personal_session_key("carla")
    main_running = running_retirement_turn!(db, main_key)

    pending = [
      retirement_source(db, "pending retirement first"),
      retirement_source(db, "pending retirement second")
    ]

    for source <- pending, do: assert(enqueue_ready_source!(db, source) == source)

    # Authored attachment/address/scope bytes survive retargeting. Client identity
    # remains reserved on the original, rather than being forged on its successor.
    attachment = "[ {\"name\": \"retained.txt\", \"url\": \"attachment://retirement\"} ]"
    first_pending = hd(pending)

    identity =
      JSON.encode!(%{
        "targetSessionKey" => "retiring",
        "deviceId" => "retirement-device",
        "clientMessageId" => "retirement-client",
        "sourceWakeId" => first_pending.wake_id,
        "payloadSha256" =>
          Base.encode16(:crypto.hash(:sha256, first_pending.prompt), case: :lower),
        "createdAt" => first_pending.created_at
      })

    assert {:ok, []} =
             DB.query(
               db,
               "UPDATE wakes SET sourceAttachments=?2,sourceClientIdentity=?3 WHERE wakeId=?1",
               [first_pending.wake_id, attachment, identity]
             )

    assert %{state: "retired"} = Org.retire(db, "retiring", "user:carla", 1_000)
    assert_immutable_retirement_chain(db, admitted, history)

    replacements =
      for source <- pending do
        assert %{
                 requester: "tightbeam:retirement",
                 reason: "target_retired",
                 source_kind: "session_transition",
                 source_id: "retiring",
                 outcome: "replacement",
                 replacement_wake_id: replacement_id
               } =
                 cancellation(db, source.wake_id)

        assert is_binary(replacement_id)
        replacement = Wakes.get(db, replacement_id)
        assert replacement.state == "pending"
        assert replacement.session_key == main_key
        assert Wakes.get(db, source.wake_id).state == "canceled"
        assert Wakes.get(db, source.wake_id).prompt == source.prompt
        assert NoticeBatcher.source_refs(db, source.wake_id) == []
        assert NoticeBatcher.source_refs(db, replacement_id) == []
        assert cancellation(db, replacement_id) == nil

        for field <- [
              :prompt,
              :origin,
              :creator_session_key,
              :class,
              :class_election,
              :delivery_rule,
              :due_at,
              :assignment_id,
              :work_item_id
            ] do
          assert Map.fetch!(replacement, field) == Map.fetch!(source, field)
        end

        assert {:ok, [raw]} =
                 DB.query(
                   db,
                   "SELECT sourceAttachments,sourceAddress,sourceVisibilityScope FROM wakes WHERE wakeId=?1",
                   [source.wake_id]
                 )

        assert {:ok, [^raw]} =
                 DB.query(
                   db,
                   "SELECT sourceAttachments,sourceAddress,sourceVisibilityScope FROM wakes WHERE wakeId=?1",
                   [replacement_id]
                 )

        assert {:ok, [[nil]]} =
                 DB.query(db, "SELECT sourceClientIdentity FROM wakes WHERE wakeId=?1", [
                   replacement_id
                 ])

        replacement
      end

    assert {:ok, [[^attachment, ^identity]]} =
             DB.query(
               db,
               "SELECT sourceAttachments,sourceClientIdentity FROM wakes WHERE wakeId=?1",
               [first_pending.wake_id]
             )

    assert {:ok, [[reserved_id]]} =
             DB.query(
               db,
               "SELECT wakeId FROM wakes WHERE json_extract(sourceClientIdentity,'$.clientMessageId')='retirement-client'"
             )

    assert reserved_id == first_pending.wake_id

    for replacement <- replacements do
      refute replacement.wake_id in Enum.map(
               Wakes.digest_members(db, history.carrier.wake_id),
               & &1.wake_id
             )
    end

    assert NoticeBatcher.recover(db) == []
    before_restart = retirement_delivery_snapshot(db)
    assert :ok = stop_supervised(:retirement_history_db)
    db = start_supervised!({DB, db_opts}, id: :retirement_history_db)
    assert :ok = Tightbeam.Schema.ensure_all(db)
    assert :ok = DB.assert_base_admitted!(db, prepared.base)
    assert retirement_delivery_snapshot(db) == before_restart
    assert_immutable_retirement_chain(db, admitted, history)
    assert NoticeBatcher.recover(db) == []
    assert retirement_delivery_snapshot(db) == before_restart

    # Replacement creation order is its own durable order, not the canceled
    # source's old position. Observe that order before the readiness transition.
    assert {:ok, replacement_order} =
             DB.query(
               db,
               "SELECT wakeId FROM wakes WHERE state='pending' AND sessionKey=?1 AND consumer='prompt' AND digest=0 ORDER BY createdAt,rowid",
               [main_key]
             )

    by_id = Map.new(replacements, &{&1.wake_id, &1})
    ordered = Enum.map(replacement_order, fn [id] -> Map.fetch!(by_id, id) end)
    assert length(ordered) == length(pending)
    finish_retirement_turn!(db, main_running, ordered)
    replacement_history = admit_retirement_sources!(db, main_key, ordered)
    assert replacement_history.batch.release_cause == "turn-boundary"
    refute replacement_history.carrier.wake_id == history.carrier.wake_id
    assert_immutable_retirement_chain(db, admitted, history)

    for source <- pending do
      assert Wakes.get(db, source.wake_id).state == "canceled"
      assert NoticeBatcher.source_refs(db, source.wake_id) == []

      assert {:ok, [[0]]} =
               DB.query(db, "SELECT count(*) FROM turns WHERE wakeId=?1", [source.wake_id])

      assert cancellation(db, source.wake_id).reason == "target_retired"
    end

    for replacement <- ordered, do: assert(cancellation(db, replacement.wake_id) == nil)

    assert Enum.map(NoticeBatcher.members(db, replacement_history.batch.batch_id), & &1.payload) ==
             Enum.map(ordered, & &1.prompt)

    assert {:ok, retained} =
             DB.transaction(
               db,
               &NoticeBatcher.delivery_attachments_in_txn(&1, replacement_history.carrier.wake_id)
             )

    assert retained == JSON.decode!(attachment)
    assert {:ok, [[2]]} = DB.query(db, "SELECT count(*) FROM wakes WHERE digest=1")
    assert {:ok, [[4]]} = DB.query(db, "SELECT count(*) FROM turns")
    assert {:ok, [[6]]} = DB.query(db, "SELECT count(*) FROM wakes WHERE digest=0")
    assert {:ok, [[2]]} = DB.query(db, "SELECT count(*) FROM wake_cancellations")

    delivered = retirement_delivery_snapshot(db)
    assert NoticeBatcher.recover(db) == []
    assert Wakes.materialize_digests(db) == []
    assert retirement_delivery_snapshot(db) == delivered
    assert :ok = stop_supervised(:retirement_history_db)
    db = start_supervised!({DB, db_opts}, id: :retirement_history_db)
    assert :ok = Tightbeam.Schema.ensure_all(db)
    assert retirement_delivery_snapshot(db) == delivered
    assert NoticeBatcher.recover(db) == []
    assert Wakes.materialize_digests(db) == []
    assert retirement_delivery_snapshot(db) == delivered
    assert_immutable_retirement_chain(db, admitted, history)
    assert_immutable_retirement_chain(db, ordered, replacement_history)
    assert File.read!(Path.join(prepared.base, "build-owner.json")) == owner_marker
    assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
  end

  test "retirement after actual admission preserves the immutable carrier and turn", %{db: db} do
    ensure_legacy_main(db)
    Org.create(db, base(%{session_key: "retiring", display_name: "Retiring"}))
    Roles.create!(db, "reviewer", "carla", "retiring")
    start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})

    original =
      Wakes.schedule(db, %{
        session_key: "retiring",
        target_role: "reviewer",
        origin: "process:tightbeam",
        creator_session_key: "agent:sender",
        prompt: "retirement after actual admission",
        due_at: 0,
        class: "fyi"
      })

    assert [carrier_id] = Wakes.materialize_digests(db, original.due_at)

    assert [%{batch_id: batch_id, member_state: "included", batch_state: "delivered"}] =
             NoticeBatcher.source_refs(db, original.wake_id)

    committed = NoticeBatcher.batch(db, batch_id)
    assert committed.delivery_wake_id == carrier_id
    assert committed.envelope =~ original.prompt
    assert Wakes.get(db, original.wake_id).state == "fired"
    assert Wakes.get(db, carrier_id).state == "fired"

    assert {:ok, [["retiring", "queued", actual_prompt]]} =
             DB.query(db, "SELECT sessionKey,status,prompt FROM turns WHERE wakeId=?1", [
               carrier_id
             ])

    assert actual_prompt == "[from process:tightbeam]\n\n" <> committed.envelope

    assert {:ok, [actual_turn]} =
             DB.query(db, "SELECT * FROM turns WHERE wakeId=?1", [carrier_id])

    members = NoticeBatcher.members(db, batch_id)
    carrier = Wakes.get(db, carrier_id)

    assert %{state: "retired"} = Org.retire(db, "retiring", "user:carla", 1_000)
    assert NoticeBatcher.batch(db, batch_id) == committed
    assert NoticeBatcher.members(db, batch_id) == members
    assert Wakes.get(db, carrier_id) == carrier
    assert Wakes.get(db, original.wake_id).state == "fired"
    assert Wakes.get(db, original.wake_id).prompt == original.prompt
    assert cancellation(db, original.wake_id) == nil
    assert Enum.map(Wakes.digest_members(db, carrier_id), & &1.wake_id) == [original.wake_id]

    assert {:ok, [^actual_turn]} =
             DB.query(db, "SELECT * FROM turns WHERE wakeId=?1", [carrier_id])

    assert NoticeBatcher.recover(db) == []
    assert Wakes.materialize_digests(db) == []
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM turns")
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM wakes WHERE digest=1")
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM wakes WHERE digest=0")
    assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
  end

  test "retirement after terminal carrier preserves the one fired delivery path", %{db: db} do
    ensure_legacy_main(db)
    Org.create(db, base(%{session_key: "retiring", display_name: "Retiring"}))
    Roles.create!(db, "reviewer", "carla", "retiring")
    start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})

    original =
      Wakes.schedule(db, %{
        session_key: "retiring",
        target_role: "reviewer",
        origin: "process:tightbeam",
        creator_session_key: "agent:sender",
        prompt: "after terminal carrier",
        due_at: 0,
        class: "fyi"
      })

    assert [carrier_id] = Wakes.materialize_digests(db, original.due_at)

    assert [%{batch_id: batch_id, member_state: "included", batch_state: "delivered"}] =
             NoticeBatcher.source_refs(db, original.wake_id)

    committed = NoticeBatcher.batch(db, batch_id)
    assert committed.delivery_wake_id == carrier_id
    assert committed.envelope =~ original.prompt

    assert {:ok, %{seq: seq, wake_id: ^carrier_id, owner_lease: lease}} =
             Tightbeam.Ledger.claim_next(db, "retiring", "org-terminal-carrier-fixture")

    assert :ok =
             Tightbeam.Ledger.finish(db, seq, "failed", "fixture terminal failure",
               owner_lease: lease
             )

    assert {:ok, [["failed", "fixture terminal failure", actual_prompt]]} =
             DB.query(db, "SELECT status,error,prompt FROM turns WHERE seq=?1", [seq])

    assert actual_prompt == "[from process:tightbeam]\n\n" <> committed.envelope

    # A terminal turn does not undo the already committed delivery boundary.
    NoticeBatcher.delivery_terminal_failure(db, carrier_id, :skipped, 1_000)
    assert NoticeBatcher.batch(db, batch_id) == committed

    assert {:ok, [terminal_turn]} = DB.query(db, "SELECT * FROM turns WHERE seq=?1", [seq])
    members = NoticeBatcher.members(db, batch_id)
    carrier = Wakes.get(db, carrier_id)
    assert Wakes.get(db, original.wake_id).state == "fired"
    assert Wakes.get(db, carrier_id).state == "fired"

    assert %{state: "retired"} = Org.retire(db, "retiring", "user:carla", 1_000)
    assert NoticeBatcher.batch(db, batch_id) == committed
    assert NoticeBatcher.members(db, batch_id) == members
    assert Wakes.get(db, carrier_id) == carrier
    assert Enum.map(Wakes.digest_members(db, carrier_id), & &1.wake_id) == [original.wake_id]
    assert Wakes.get(db, original.wake_id).state == "fired"
    assert Wakes.get(db, original.wake_id).prompt == original.prompt
    assert cancellation(db, original.wake_id) == nil
    assert {:ok, [^terminal_turn]} = DB.query(db, "SELECT * FROM turns WHERE seq=?1", [seq])
    assert NoticeBatcher.recover(db) == []
    assert Wakes.materialize_digests(db) == []
    assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM turns")
    assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM wakes WHERE digest=1")
    assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM wakes WHERE digest=0")
    assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
  end

  test "retirement validates its caller before state or wake mutation", %{db: db} do
    session = Org.create(db, base(%{session_key: "retiring", display_name: "Retiring"}))

    wake =
      Wakes.schedule(db, %{
        session_key: "retiring",
        origin: "user:carla",
        prompt: "still pending",
        due_at: 9_000
      })

    for principal <- ["", nil] do
      assert_raise ArgumentError, ~r/retirement requires a non-empty principal/, fn ->
        Org.retire(db, "retiring", principal)
      end

      assert %{state: "active", updated_at: updated_at} = Org.get(db, "retiring")
      assert updated_at == session.updated_at
      assert Wakes.get(db, wake.wake_id).state == "pending"
      assert cancellation(db, wake.wake_id) == nil
    end
  end

  test "a retirement read failure precedes the write and the committed result needs no read", %{
    db: db
  } do
    key = "retiring"
    %{cli_token: token} = Org.create(db, base(%{session_key: key, display_name: "Retiring"}))
    principal = "user:" <> Org.get(db, key).owner_user_id
    refusing_reader = start_supervised!({RetirementReader, %{db: db, fail_read?: true}})

    assert_raise DB.Error, "session reader unavailable", fn ->
      Org.retire(refusing_reader, key, principal)
    end

    assert %{state: "active"} = Org.get(db, key)
    stop_supervised!(RetirementReader)

    reader = start_supervised!({RetirementReader, %{db: db, fail_read?: false}})
    assert %{state: "retired", cli_token: ^token} = Org.retire(reader, key, principal)

    assert_raise ArgumentError, "unknown session: missing", fn ->
      Org.retire(db, "missing", principal)
    end
  end

  test "concurrent retirement commits one state transition and one cancellation carrier", %{
    db: db
  } do
    Org.create(db, base(%{session_key: "retiring", display_name: "Retiring"}))

    wake =
      Wakes.schedule(db, %{
        session_key: "retiring",
        origin: "user:carla",
        prompt: "cancel once",
        due_at: 9_000
      })

    results =
      for _ <- 1..2 do
        Task.async(fn -> Org.retire(db, "retiring", "user:carla", 1_000) end)
      end
      |> Task.await_many()

    assert Enum.all?(results, &(&1.state == "retired"))
    assert Wakes.get(db, wake.wake_id).state == "canceled"

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT COUNT(*) FROM wake_cancellations WHERE wakeId=?1", [
               wake.wake_id
             ])

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT COUNT(*) FROM sessions WHERE sessionKey='retiring'")
  end

  test "retirement readdresses a linked notice to Main without a liveness trigger", %{
    db: db
  } do
    ensure_legacy_main(db)
    main_key = Org.personal_session_key("carla")
    Org.create(db, base(%{session_key: "retiring", display_name: "Retiring"}))

    :ok =
      DB.execute(
        db,
        "INSERT INTO work_items (id,title,ownerUserId,state,createdByUser,createdContextKnown,createdAt) VALUES ('orphan','orphan','carla','open','carla',0,1)"
      )

    wake =
      Wakes.schedule(db, %{
        session_key: "retiring",
        origin: "user:carla",
        prompt: "linked",
        due_at: 9_000,
        work_item_id: "orphan"
      })

    assert %{state: "retired"} = Org.retire(db, "retiring", "user:carla", 1_000)

    assert %{state: "pending", session_key: ^main_key, target_gate: 1, work_item_id: "orphan"} =
             Wakes.get(db, wake.wake_id)

    assert cancellation(db, wake.wake_id) == nil
  end

  test "spawned-by provenance is retained", %{db: db} do
    Org.create(
      db,
      base(%{session_key: "root", display_name: "Root", handle: "orchestrator:news"})
    )

    child =
      Org.create(
        db,
        base(%{
          session_key: "child",
          display_name: "Child",
          origin: "agent:orchestrator:news",
          spawned_by: "root",
          archetype: "reviewer",
          harness: "codex",
          provider: "openai",
          model: Model.new("gpt-5.6-sol", effort: "high")
        })
      )

    assert child.spawned_by == "root"
    assert child.provider == "openai"
  end

  test "rename and set_model update the row", %{db: db} do
    original = Org.create(db, base(%{session_key: "k1"}))
    renamed = Org.rename(db, "k1", "Renamed")
    selection = Model.new("claude-fable-5", effort: "high", context: "1m")
    updated = Org.set_model(db, "k1", selection, "anthropic")

    assert renamed.display_name == "Renamed"
    assert updated.model == selection
    assert updated.provider == "anthropic"
    assert updated.updated_at >= original.updated_at

    # The row holds the identity in COLUMNS. A context variant and a reasoning
    # level are different questions and never share a slot: stored packed, the
    # `1m` here would be indistinguishable from an effort named `1m`.
    {:ok, rows} =
      DB.query(db, """
      SELECT displayName, model, thinkingLevel, modelContext, provider
      FROM sessions WHERE sessionKey = 'k1'
      """)

    assert rows == [["Renamed", "claude-fable-5", "high", "1m", "anthropic"]]
  end

  test "a provider-only change commits even when the harness and model match", %{db: db} do
    Application.put_env(:tightbeam, :registry_routes, true)

    original =
      Org.create(
        db,
        base(%{
          session_key: "named-pi-route",
          harness: "pi",
          provider: "opencode_go",
          model: Model.new("spark/model")
        })
      )

    assert %{harness: "pi", model: model, provider: "local_openai"} =
             Org.set_model(db, original.session_key, original.model, "local_openai")

    assert model == original.model
    assert %{provider: "local_openai"} = Org.get(db, original.session_key)
  end

  test "without registry routes a provider-only change is a duplicate", %{db: db} do
    original =
      Org.create(
        db,
        base(%{
          session_key: "legacy-pi-route",
          harness: "pi",
          provider: "opencode_go",
          model: Model.new("spark/model")
        })
      )

    assert %{provider: "opencode_go"} =
             Org.set_model(db, original.session_key, original.model, "local_openai")

    assert %{provider: "opencode_go"} = Org.get(db, original.session_key)
  end

  test "display names are unique across retained sessions and rename preserves identity", %{
    db: db
  } do
    original =
      Org.create(db, base(%{session_key: "stable-session-key", display_name: "Original Label"}))

    retired =
      Org.create(db, base(%{session_key: "retired-label", display_name: "Reserved Label"}))

    assert %{state: "retired"} = Org.retire(db, retired.session_key, "test-principal", 1_000)
    Org.create(db, base(%{session_key: "unicode-owner", display_name: "Straße"}))

    collision =
      assert_raise Org.DisplayNameError, fn ->
        Org.create(db, base(%{session_key: "unicode-collision", display_name: "  STRASSE  "}))
      end

    assert collision.code == "display_name_taken"

    empty =
      assert_raise Org.DisplayNameError, fn ->
        Org.create(db, base(%{session_key: "empty-label", display_name: "  \t "}))
      end

    assert empty.code == "display_name_empty"

    collision =
      assert_raise Org.DisplayNameError, fn ->
        Org.rename(db, original.session_key, "  strasse ")
      end

    assert collision.code == "display_name_taken"

    collision =
      assert_raise Org.DisplayNameError, fn ->
        Org.rename(db, original.session_key, " reserved label ")
      end

    assert collision.code == "display_name_taken"

    empty =
      assert_raise Org.DisplayNameError, fn ->
        Org.rename(db, original.session_key, "  \t ")
      end

    assert empty.code == "display_name_empty"

    renamed = Org.rename(db, original.session_key, "  ATC PO  ")
    assert renamed.display_name == "  ATC PO  "
    assert renamed.session_key == original.session_key
    assert renamed.origin == original.origin
    assert renamed.spawned_by == original.spawned_by
    assert Org.get(db, "stable-session-key").display_name == "  ATC PO  "
    assert Org.get(db, "Original Label") == nil

    unchanged = Org.rename(db, original.session_key, "  ATC PO  ")
    assert unchanged.display_name == renamed.display_name
    assert unchanged.updated_at == renamed.updated_at

    released_name =
      Org.create(db, base(%{session_key: "old-label-reused", display_name: "Original Label"}))

    assert released_name.display_name == "Original Label"
    assert Org.get(db, original.session_key).display_name == "  ATC PO  "
  end

  test "legacy duplicate labels remain unchanged but cannot be newly claimed", %{db: db} do
    first =
      Org.create(db, base(%{session_key: "legacy-label-one", display_name: "First label"}))

    second =
      Org.create(db, base(%{session_key: "legacy-label-two", display_name: "Second label"}))

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET displayName='Legacy label' WHERE sessionKey=?1", [
        first.session_key
      ])

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET displayName=' legacy LABEL ' WHERE sessionKey=?1", [
        second.session_key
      ])

    first_before = Org.get(db, first.session_key)
    unchanged = Org.rename(db, first.session_key, first_before.display_name)

    assert unchanged.session_key == first.session_key
    assert unchanged.display_name == "Legacy label"
    assert unchanged.updated_at == first_before.updated_at

    collision =
      assert_raise Org.DisplayNameError, fn ->
        Org.rename(db, first.session_key, " LEGACY label ")
      end

    assert collision.code == "display_name_taken"

    collision =
      assert_raise Org.DisplayNameError, fn ->
        Org.create(db, base(%{session_key: "legacy-label-three", display_name: "legacy LABEL"}))
      end

    assert collision.code == "display_name_taken"
    assert Org.get(db, first.session_key).display_name == "Legacy label"
    assert Org.get(db, second.session_key).display_name == " legacy LABEL "
    assert Org.get(db, "legacy-label-three") == nil
  end

  test "pointer chain is append-only and current is latest", %{db: db} do
    Org.create(db, base(%{session_key: "k1"}))
    Org.append_pointer(db, "k1", "uuid-1", "created")
    Org.append_pointer(db, "k1", "uuid-2", "loaded")
    latest = Org.append_pointer(db, "k1", "uuid-3", "fallback")

    assert Org.current_pointer(db, "k1") == latest
    assert Enum.map(Org.pointer_chain(db, "k1"), & &1.reason) == ["created", "loaded", "fallback"]

    {:ok, [[count]]} =
      DB.query(db, "SELECT COUNT(*) FROM harness_pointers WHERE sessionKey = 'k1'")

    assert count == 3
  end

  test "pointer persists canonical source session identity with reverse uniqueness", %{db: db} do
    Org.create(db, base(%{session_key: "k1"}))
    pointer = Org.append_pointer(db, "k1", "shared-harness-id", "created")

    assert pointer.harness == "claude"
    assert pointer.machine == "testhost"

    assert pointer.source_session_ref ==
             Org.source_session_ref("claude", "testhost", "shared-harness-id")

    Org.append_pointer(db, "k1", "shared-harness-id", "loaded")
    Org.create(db, base(%{session_key: "k2", display_name: "Second pointer session"}))

    assert_raise Tightbeam.DB.Error, ~r/already belongs to another parent/, fn ->
      Org.append_pointer(db, "k2", "shared-harness-id", "created")
    end
  end

  test "schema constraints reject invalid enums and duplicate handles", %{db: db} do
    assert_raise Tightbeam.DB.Error, ~r/CHECK constraint/, fn ->
      Org.create(db, base(%{session_key: "bad", harness: " "}))
    end

    Org.create(db, base(%{session_key: "one", display_name: "First handle", handle: "agent"}))

    assert_raise Tightbeam.DB.Error, ~r/UNIQUE constraint/, fn ->
      Org.create(db, base(%{session_key: "two", display_name: "Second handle", handle: "agent"}))
    end

    assert_raise ArgumentError, "unknown session: missing", fn ->
      Org.rename(db, "missing", "Nope")
    end
  end

  defp cancellation(db, wake_id) do
    case DB.query(
           db,
           """
           SELECT requesterId,reasonKind,causalSourceKind,causalSourceId,outcomeKind,
                  replacementWakeId,workImpactKind,actionNeeded
           FROM wake_cancellations WHERE wakeId=?1
           """,
           [wake_id]
         ) do
      {:ok, []} ->
        nil

      {:ok,
       [
         [
           requester,
           reason,
           source_kind,
           source_id,
           outcome,
           replacement_wake_id,
           work_impact,
           action_needed
         ]
       ]} ->
        %{
          requester: requester,
          reason: reason,
          source_kind: source_kind,
          source_id: source_id,
          outcome: outcome,
          replacement_wake_id: replacement_wake_id,
          work_impact: work_impact,
          action_needed: action_needed
        }
    end
  end

  defp selected_retirement_source(db, prompt) do
    ensure_legacy_main(db)
    Org.create(db, base(%{session_key: "retiring", display_name: "Retiring"}))
    Roles.create!(db, "reviewer", "carla", "retiring")
    start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})
    running = running_retirement_turn!(db, "retiring")
    original = retirement_source(db, prompt)
    assert enqueue_ready_source!(db, original) == original
    %{original: original, running: running}
  end

  defp retirement_source(db, prompt) do
    Wakes.schedule(db, %{
      session_key: "retiring",
      target_role: "reviewer",
      origin: "process:tightbeam",
      creator_session_key: "agent:sender",
      prompt: prompt,
      due_at: 0,
      class: "fyi"
    })
  end

  defp enqueue_ready_source!(db, wake) do
    assert Wakes.get(db, wake.wake_id).state == "pending"
    assert NoticeBatcher.source_refs(db, wake.wake_id) == []
    assert NoticeBatcher.recover(db) == []
    assert Wakes.get(db, wake.wake_id).state == "pending"
    assert NoticeBatcher.source_refs(db, wake.wake_id) == []

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT count(*) FROM turns WHERE wakeId=?1", [wake.wake_id])

    wake
  end

  defp running_retirement_turn!(db, session_key) do
    assert {:ok, seq} =
             Tightbeam.Ledger.enqueue(db, %{
               session_key: session_key,
               message_id: "retirement-busy-#{session_key}",
               origin: "agent:recipient",
               prompt: "owned retirement busy fixture"
             })

    assert {:ok, %{seq: ^seq, owner_lease: lease} = turn} =
             Tightbeam.Ledger.claim_next(db, session_key, "org-retirement-fixture")

    assert is_binary(lease)
    turn
  end

  defp finish_retirement_turn!(db, turn, sources) do
    assert :ok =
             Tightbeam.Ledger.finish(db, turn.seq, "delivered", nil,
               owner_lease: turn.owner_lease
             )

    # Pin only the eligibility clock after completing the genuinely owned turn.
    boundary = Enum.max(Enum.map(sources, & &1.created_at)) + 1

    assert {:ok, []} =
             DB.query(db, "UPDATE turns SET endedAt=?2 WHERE seq=?1 AND status='delivered'", [
               turn.seq,
               boundary
             ])

    assert {:ok, [["delivered", ^boundary]]} =
             DB.query(db, "SELECT status,endedAt FROM turns WHERE seq=?1", [turn.seq])
  end

  defp admit_retirement_sources!(db, session_key, sources) do
    assert [carrier_id] = NoticeBatcher.recover(db)
    first = hd(sources)

    assert [%{batch_id: batch_id, member_state: "included", batch_state: "delivered"}] =
             NoticeBatcher.source_refs(db, first.wake_id)

    batch = NoticeBatcher.batch(db, batch_id)
    assert batch.state == "delivered"
    assert batch.delivery_wake_id == carrier_id
    assert batch.member_count == length(sources)

    assert Enum.map(Wakes.digest_members(db, carrier_id), & &1.wake_id) ==
             Enum.map(sources, & &1.wake_id)

    assert Enum.map(NoticeBatcher.members(db, batch_id), & &1.payload) ==
             Enum.map(sources, & &1.prompt)

    positions =
      for source <- sources do
        assert source.prompt != ""
        {position, _} = :binary.match(batch.envelope, source.prompt)
        position
      end

    assert positions == Enum.sort(positions)
    assert length(Enum.uniq(positions)) == length(sources)

    assert {:ok, [[^session_key, "queued", actual_prompt]]} =
             DB.query(db, "SELECT sessionKey,status,prompt FROM turns WHERE wakeId=?1", [
               carrier_id
             ])

    assert actual_prompt == "[from process:tightbeam]\n\n" <> batch.envelope

    assert {:ok, [actual_turn]} =
             DB.query(db, "SELECT * FROM turns WHERE wakeId=?1", [carrier_id])

    history = %{
      batch: batch,
      members: NoticeBatcher.members(db, batch_id),
      carrier: Wakes.get(db, carrier_id),
      turn: actual_turn
    }

    assert_immutable_retirement_chain(db, sources, history)
    history
  end

  defp retirement_delivery_snapshot(db) do
    Map.new(~w(wakes wake_cancellations notice_batches notice_batch_members turns), fn table ->
      assert {:ok, rows} = DB.query(db, "SELECT * FROM #{table} ORDER BY rowid")
      {table, rows}
    end)
  end

  defp ensure_legacy_main(db) do
    key = Org.personal_session_key("carla")

    Org.create(
      db,
      base(%{session_key: key, kind: "main", is_built_in: true, adopted: true})
    )
  end

  defp assert_immutable_retirement_chain(db, sources, history) do
    carrier_id = history.carrier.wake_id
    assert NoticeBatcher.batch(db, history.batch.batch_id) == history.batch
    assert NoticeBatcher.members(db, history.batch.batch_id) == history.members
    assert Wakes.get(db, carrier_id) == history.carrier
    assert history.carrier.state == "fired"
    assert history.batch.state == "delivered"

    assert history.batch.envelope_sha256 ==
             Base.encode16(:crypto.hash(:sha256, history.batch.envelope), case: :lower)

    assert is_binary(carrier_id)

    assert {:ok, [[1]]} =
             DB.query(db, "SELECT count(*) FROM wakes WHERE digest=1 AND wakeId=?1", [carrier_id])

    assert {:ok, [actual_turn]} =
             DB.query(db, "SELECT * FROM turns WHERE wakeId=?1", [carrier_id])

    assert actual_turn == history.turn

    assert Enum.map(Wakes.digest_members(db, carrier_id), & &1.wake_id) ==
             Enum.map(sources, & &1.wake_id)

    for {source, member} <- Enum.zip(sources, history.members) do
      assert member.source_wake_id == source.wake_id
      assert member.sender_principal == source.origin
      assert member.class == source.class
      assert member.payload == source.prompt
      assert Wakes.get(db, source.wake_id).state == "fired"
      assert Wakes.get(db, source.wake_id).prompt == source.prompt
      assert cancellation(db, source.wake_id) == nil

      assert [
               %{
                 member_state: "included",
                 delivery_wake_id: ^carrier_id,
                 batch_state: "delivered"
               }
             ] = NoticeBatcher.source_refs(db, source.wake_id)

      assert {:ok, [[0]]} =
               DB.query(db, "SELECT count(*) FROM turns WHERE wakeId=?1", [source.wake_id])
    end
  end
end
