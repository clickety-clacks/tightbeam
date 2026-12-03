[payload, base] = System.argv()
true = Path.expand(payload) == Path.expand(Application.app_dir(:tightbeam))
false = File.exists?(base)
{:ok, _} = Application.ensure_all_started(:exqlite)
{:ok, _} = Application.ensure_all_started(:crypto)
Application.put_env(:tightbeam, :autostart, false)
Application.put_env(:tightbeam, :base_dir, base)
import ExUnit.Assertions
alias Tightbeam.{ConnRegistry, DB, Model, NoticeBatcher, Org, Schema, Wakes}
alias Tightbeam.NoticeBatcherFixture.LaneStub

{:ok, db} =
  DB.start_link(path: Path.join(base, "state.db"), name: nil, guard_inputs: [])

try do
  :ok = Schema.ensure_all(db)
  :ok = DB.assert_base_admitted!(db, base)
  marker = File.read!(Path.join(base, "build-owner.json"))

  :ok =
    DB.execute(
      db,
      "INSERT OR IGNORE INTO users (userId, isAdmin, createdAt) VALUES ('recipient-owner', 0, 1)"
    )

  Org.create(db, %{
    session_key: "agent:recipient",
    display_name: "agent:recipient",
    owner_user_id: "recipient-owner",
    origin: "user:recipient-owner",
    archetype: "default",
    host: "testhost",
    harness: "claude",
    provider: "anthropic",
    model: Model.new("fable")
  })

  {:ok, policy} =
    DB.transaction(db, fn txn ->
      Org.apply_notice_batching_lane_policy_in_txn(
        txn,
        %{session_key: "agent:recipient", target_role: nil},
        false,
        "notice-batching-test-policy:cold-restart",
        "agent:test-policy",
        "acceptance-fixture",
        1
      )
    end)

  refute policy.enabled

  source =
    Wakes.schedule(db, %{
      session_key: "agent:recipient",
      origin: "process:tightbeam",
      creator_session_key: "agent:sender",
      prompt: "routine",
      due_at: 0,
      class: "fyi"
    })

  assert NoticeBatcher.source_refs(db, source.wake_id) == []

  predecessor_id = "predecessor-batch"

  assert {:ok, [[address, scope]]} =
           DB.query(db, "SELECT sourceAddress,sourceVisibilityScope FROM wakes WHERE wakeId=?1", [
             source.wake_id
           ])

  envelope = "Historical sealed envelope\n" <> source.prompt
  envelope_hash = Base.encode16(:crypto.hash(:sha256, envelope), case: :lower)

  assert {:ok, []} =
           DB.query(
             db,
             """
             INSERT INTO notice_batches (batchId,recipientAddress,sessionKey,visibilityScope,
               policyRevision,state,dueAt,openedAt,sealedAt,releaseCause,deliveryToken,envelope,
               envelopeSha256,memberCount,renderedBytes)
             VALUES (?1,?2,?3,?4,'captured-predecessor','sealed',?5,?6,?6,'idle',
               'predecessor-token',?7,?8,1,?9)
             """,
             [
               predecessor_id,
               address,
               source.session_key,
               scope,
               source.due_at,
               source.created_at,
               envelope,
               envelope_hash,
               byte_size(envelope)
             ]
           )

  assert {:ok, []} =
           DB.query(
             db,
             """
             INSERT INTO notice_batch_members (memberId,batchId,sourceWakeId,policyRef,
               recipientAddress,visibilityScope,publicationSeq,policyRevision,senderPrincipal,
               cause,class,payload,renderedBytes,state,addedAt)
             VALUES ('predecessor-member',?1,?2,?3,?4,?5,1,'captured-predecessor',?6,
               'wake','fyi',?7,?8,'included',?9)
             """,
             [
               predecessor_id,
               source.wake_id,
               NoticeBatcher.policy_ref(source.wake_id),
               address,
               scope,
               source.origin,
               source.prompt,
               byte_size(source.prompt),
               source.created_at
             ]
           )

  assert %{state: "sealed", delivery_wake_id: nil} = NoticeBatcher.batch(db, predecessor_id)

  assert [%{batch_id: ^predecessor_id, member_state: "included", delivery_wake_id: nil}] =
           NoticeBatcher.source_refs(db, source.wake_id)

  assert {:ok, [[0]]} = DB.query(db, "SELECT count(*) FROM wakes WHERE digest=1")
  :ok = GenServer.stop(db)
  refute Process.alive?(db)

  {:ok, _registry} = ConnRegistry.start_link(name: Tightbeam.ConnRegistry)
  {:ok, _lane} = LaneStub.start_link(Tightbeam.LaneManager)

  {:ok, reopened} =
    DB.start_link(path: Path.join(base, "state.db"), name: nil, guard_inputs: [])

  try do
    :ok = Schema.ensure_all(reopened)
    :ok = DB.assert_base_admitted!(reopened, base)
    [carrier_id] = NoticeBatcher.recover(reopened, source.due_at)

    assert %{state: "canceled", delivery_wake_id: nil} =
             NoticeBatcher.batch(reopened, predecessor_id)

    assert %{batch_id: batch_id, member_state: "included", batch_state: "delivered"} =
             Enum.find(NoticeBatcher.source_refs(reopened, source.wake_id), fn ref ->
               ref.delivery_wake_id == carrier_id
             end)

    batch = NoticeBatcher.batch(reopened, batch_id)

    assert {:ok, [[1]]} =
             DB.query(reopened, "SELECT count(*) FROM wakes WHERE wakeId=?1", [carrier_id])

    assert Enum.map(Wakes.digest_members(reopened, carrier_id), & &1.wake_id) == [source.wake_id]

    assert %{wake_id: ^carrier_id} =
             NoticeBatcher.deliver_batch(reopened, batch_id, batch.delivery_token)

    assert [] = NoticeBatcher.recover(reopened, source.due_at)
    assert {:ok, [[1]]} = DB.query(reopened, "SELECT COUNT(*) FROM turns")

    assert {:ok, [[1]]} =
             DB.query(reopened, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [carrier_id])

    assert File.read!(Path.join(base, "build-owner.json")) == marker
    assert {:ok, []} = DB.query(reopened, "PRAGMA foreign_key_check")
  after
    GenServer.stop(reopened)
  end

  IO.puts("guarded-notice-batch-reopen: ok")
after
  if Process.alive?(db), do: GenServer.stop(db)
end
