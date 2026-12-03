defmodule Tightbeam.GatewayRecoveryFixture do
  @moduledoc false
  import ExUnit.Assertions
  alias Tightbeam.{DB, LaneManager, Ledger, Model, Org}

  # The caller owns a fresh disposable base and has not started the runtime yet.
  def seed!(db) do
    [held, healthy] =
      for label <- ["held", "healthy"] do
        key = "agent:recovery:" <> label

        Org.create(db, %{
          session_key: key,
          display_name: "Recovery " <> label,
          owner_user_id: "fixture-owner",
          origin: "process:fixture",
          archetype: "default",
          host: "testhost",
          harness: "fixture",
          provider: "fixture_provider",
          model: Model.new("fixture-model")
        })

        seq = enqueue!(db, key, "in flight")
        {:ok, %{seq: ^seq, owner_lease: lease}} = Ledger.claim_next(db, key, "fixture-owner")
        %{key: key, seq: seq, lease: lease}
      end

    follower = enqueue!(db, held.key, "queued next")

    # One valid turn gets a synthetic refusal only when its recovery transaction
    # attempts settlement. The trigger must survive the seed connection closing.
    :ok =
      DB.execute(db, """
      CREATE TRIGGER fixture_defer_one_recovery BEFORE UPDATE OF status ON turns
      WHEN OLD.seq=#{held.seq} AND OLD.status='running' AND NEW.status='failed_unknown'
      BEGIN SELECT RAISE(ABORT, 'fixture deferred settlement'); END
      """)

    %{held: held, healthy: healthy, follower: follower}
  end

  def check!(%{held: held, healthy: healthy, follower: follower}, peer, http_ok) do
    assert status(healthy.seq) == "failed_unknown"
    assert terminal_count(healthy.seq) == 1
    assert_held(held, follower)
    http_ok.()

    :ok = LaneManager.ensure_lane_quiet(held.key)
    [{owner, _}] = Registry.lookup(Tightbeam.LaneRegistry, held.key)
    # Exercise the manager's public reconcile call and wait for the exact
    # session's repair handler before checking the still-unresolved obligation.
    :ok = LaneManager.reconcile()
    assert {:ok, []} = Tightbeam.SessionLane.repair(held.key, false)
    Tightbeam.SessionLane.nudge(held.key)
    GenServer.call(owner, :diagnostic_snapshot)
    assert_held(held, follower)

    peer_seq = enqueue!(DB, peer, "healthy while another recovery is deferred")
    :ok = LaneManager.ensure_lane(peer)
    await_status(peer_seq, "delivered")
    assert terminal_count(peer_seq) == 1
    assert_held(held, follower)
    assert [{^owner, _}] = Registry.lookup(Tightbeam.LaneRegistry, held.key)
    http_ok.()

    :ok = DB.execute(DB, "DROP TRIGGER fixture_defer_one_recovery")
    :ok = LaneManager.reconcile()
    await_status(held.seq, "failed_unknown")
    assert terminal_count(held.seq) == 1
    assert terminal_count(healthy.seq) == 1
    http_ok.()
  end

  defp assert_held(held, follower) do
    assert status(held.seq) == "running"
    assert status(follower) == "queued"
    assert terminal_count(held.seq) == 0

    assert {:ok, [[held.lease]]} ==
             DB.query(DB, "SELECT ownerLease FROM turn_lifecycle_events WHERE turnSeq=?1", [
               held.seq
             ])

    assert {:ok, []} =
             DB.query(DB, "SELECT kind FROM turn_lifecycle_events WHERE turnSeq=?1", [follower])
  end

  defp enqueue!(db, key, message) do
    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: key,
        message_id: key <> ":" <> message,
        origin: "process:fixture",
        prompt: message
      })

    seq
  end

  defp terminal_count(seq) do
    {:ok, [[count]]} =
      DB.query(
        DB,
        "SELECT count(*) FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='terminal_committed'",
        [seq]
      )

    count
  end

  defp status(seq) do
    {:ok, [[value]]} = DB.query(DB, "SELECT status FROM turns WHERE seq=?1", [seq])
    value
  end

  defp await_status(seq, expected) do
    Enum.reduce_while(1..400, nil, fn _, _ ->
      if status(seq) == expected do
        {:halt, :ok}
      else
        Process.sleep(25)
        {:cont, nil}
      end
    end)

    assert status(seq) == expected
  end
end
