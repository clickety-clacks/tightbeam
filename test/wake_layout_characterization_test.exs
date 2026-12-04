defmodule Tightbeam.WakeLayoutCharacterizationTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Gateway, Ledger, NoticeBatcher, Schema, StateResources, Wakes}

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)

    :ok =
      DB.execute(db, """
      INSERT INTO users(userId,isAdmin,createdAt) VALUES ('owner',1,1);
      INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,
        provider,model,host,state,createdAt,updatedAt)
      VALUES ('recipient','Recipient','owner','user:owner','default','claude',
        'anthropic','fable','testhost','active',1,1);
      """)

    %{db: db}
  end

  test "session listing and delivery keep their distinct order and eligibility", %{db: db} do
    schedule(db, "z-first", %{prompt: "Filed first"})
    schedule(db, "a-second", %{prompt: "Filed second"})
    schedule(db, "urgent", %{class: "input-needed", prompt: "Needs input"})
    schedule(db, "future", %{due_at: 2})
    schedule(db, "fact", %{condition_kind: "ready", due_at: 0})
    :ok = DB.execute(db, "UPDATE wakes SET createdAt=1")

    assert Enum.map(Wakes.list_for_session(db, "recipient"), & &1.wake_id) ==
             ["a-second", "fact", "future", "urgent", "z-first"]

    registry = start_supervised!({Tightbeam.ConnRegistry, name: nil})
    lane = __MODULE__.Lane
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})
    opts = [conn_registry: registry, lane_manager: lane]

    assert [carrier] = NoticeBatcher.recover(db, 1, opts, "recipient")

    assert [
             {"urgent", "Needs input", "input-needed"},
             {"z-first", "Filed first", "fyi"},
             {"a-second", "Filed second", "fyi"}
           ] ==
             Enum.map(Wakes.digest_members(db, carrier), &{&1.wake_id, &1.prompt, &1.class})

    assert {:ok, [[receipt]]} = DB.query(db, "SELECT seq FROM turns WHERE wakeId=?1", [carrier])

    for wake_id <- ["urgent", "z-first", "a-second"] do
      assert %{state: "fired", delivered_turn_seq: ^receipt} = Wakes.get(db, wake_id)
    end

    assert Enum.map(Wakes.list_pending(db), &{&1.wake_id, &1.due_at}) ==
             [{"fact", 0}, {"future", 2}]

    assert {:ok, projected} =
             DB.read_transaction(db, fn txn ->
               Wakes.delivery_projection_in_txn(txn, carrier) |> StateResources.wake()
             end)

    assert %{
             "wakeId" => ^carrier,
             "state" => "fired",
             "digest" => true,
             "deliveryStatus" => "queued"
           } =
             projected

    assert [] = NoticeBatcher.recover(db, 1, opts, "recipient")
  end

  test "terminal retry preserves its identity, turn prompt and predecessor receipt", %{db: db} do
    wake = schedule(db, "retry-root", %{prompt: "Authored bytes", class: "status-query"})

    assert {:ok, {:appended, "recipient", _, _}} =
             DB.transaction(db, fn txn ->
               Gateway.deliver_prompt_in_txn(txn, "recipient", wake.origin, wake.prompt,
                 wake_id: wake.wake_id,
                 sender: wake.origin,
                 fire_wake_in_txn: true
               )
             end)

    assert {:ok, turn} = Ledger.claim_next(db, "recipient", "test")
    turn_seq = turn.seq
    assert turn.prompt == "[from process:test]\n\nAuthored bytes"

    assert :ok =
             Ledger.finish(db, turn_seq, "failed", "HTTP 429 rate limit exceeded",
               owner_lease: turn.owner_lease
             )

    assert {:ok, _} = DB.query(db, "UPDATE turns SET endedAt=10 WHERE seq=?1", [turn_seq])

    retry_id = "wr_" <> Base.encode16(:crypto.hash(:sha256, wake.wake_id <> ":1"), case: :lower)

    for _pass <- 1..2 do
      assert {:ok, {:retry, ^retry_id}} =
               DB.transaction(db, &Wakes.preserve_failed_intent_for_terminal_in_txn(&1, turn_seq))
    end

    assert %{state: "fired", prompt: "Authored bytes", delivered_turn_seq: ^turn_seq} =
             Wakes.get(db, wake.wake_id)

    assert %{
             state: "pending",
             prompt: retry_prompt,
             due_at: 30_010,
             class: "status-query",
             delivered_turn_seq: nil,
             fired_at: nil
           } = Wakes.get(db, retry_id)

    assert retry_prompt == turn.prompt

    assert {:ok, [[^retry_id, 1, "pending"]]} =
             DB.query(
               db,
               "SELECT wakeId,attempt,outcome FROM wake_retry_attempts WHERE predecessorWakeId=?1",
               [wake.wake_id]
             )
  end

  defp schedule(db, wake_id, extra) do
    Wakes.schedule(
      db,
      Map.merge(
        %{
          wake_id: wake_id,
          session_key: "recipient",
          origin: "process:test",
          class: "fyi",
          prompt: "Wake",
          due_at: 1
        },
        extra
      )
    )
  end
end
