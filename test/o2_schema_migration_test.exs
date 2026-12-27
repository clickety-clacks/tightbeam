defmodule Tightbeam.O2SchemaMigrationTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{DB, Schema}
  alias Tightbeam.DB.Txn

  setup do
    name = String.to_atom("o2_schema_#{System.unique_integer([:positive])}")
    db = start_supervised!({DB, name: name, path: ":memory:"})
    %{db: db}
  end

  test "fresh O2 bootstrap and restart preserve nullable notice state", %{db: db} do
    assert :ok = Schema.ensure_all(db)
    assert stamp(db) == "decision-request-concise-ask-v1"
    seed_episode(db)
    assert rows(db, "SELECT noticeState FROM rail_remedy_episodes") == [[nil]]
    assert :ok = Schema.ensure_all(db)
    assert rows(db, "SELECT noticeState FROM rail_remedy_episodes") == [[nil]]
    assert rows(db, "PRAGMA foreign_key_check") == []
    assert rows(db, "PRAGMA foreign_keys") == [[1]]
    assert_two_shapes(db)
  end

  test "unknown predecessor refuses without electing an O2 shape", %{db: db} do
    assert :ok = Schema.ensure_all(db)
    :ok = DB.execute(db, "UPDATE schema_stamp SET shape='unapproved-o2-shape'")
    before = snapshot(db)
    assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end
    assert snapshot(db) == before
  end

  defp assert_two_shapes(db) do
    wake(db, "replacement")
    wake(db, "replace-me")
    wake(db, "satisfied")

    assert {:ok, :ok} =
             cancel(
               db,
               "replace-me",
               "process",
               "tightbeam:rail-remedy",
               "target_unresolvable",
               "scheduler_delivery",
               "replacement",
               true
             )

    assert {:ok, :ok} =
             cancel(
               db,
               "satisfied",
               "process",
               "tightbeam:rail-remedy",
               "superseded",
               "wake",
               "no_replacement",
               true
             )

    for {id, requester, reason, source, outcome} <- [
          {"wrong-requester", "tightbeam:other", "superseded", "wake", "no_replacement"},
          {"wrong-source", "tightbeam:rail-remedy", "superseded", "scheduler_delivery",
           "no_replacement"},
          {"wrong-reason", "tightbeam:rail-remedy", "obligation_disposed", "wake",
           "no_replacement"},
          {"wrong-outcome", "tightbeam:rail-remedy", "target_unresolvable", "scheduler_delivery",
           "no_replacement"}
        ] do
      wake(db, id)
      assert {:error, _} = cancel(db, id, "process", requester, reason, source, outcome, true)
      assert rows(db, "SELECT state FROM wakes WHERE wakeId=?1", [id]) == [["pending"]]
      assert rows(db, "SELECT wakeId FROM wake_cancellations WHERE wakeId=?1", [id]) == []
    end

    wake(db, "untyped")

    assert {:error, _} =
             DB.query(
               db,
               "UPDATE wakes SET state='canceled',canceledAt=10 WHERE wakeId='untyped'"
             )

    assert rows(db, "PRAGMA foreign_key_check") == []
  end

  defp seed_episode(db) do
    :ok =
      DB.execute(
        db,
        "INSERT INTO rail_remedy_episodes (statute,subject,status,occurrence,rewakeCount,claimToken,openedAt) VALUES ('fixture','subject','closed',1,0,'claim',1)"
      )
  end

  defp wake(db, id) do
    assert {:ok, _} =
             DB.query(
               db,
               "INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,createdAt) VALUES (?1,'fixture','process:fixture','fixture',1,1)",
               [id]
             )
  end

  defp cancel(db, id, kind, requester, reason, source, outcome, linked) do
    DB.transaction(db, fn txn ->
      Txn.q(
        txn,
        """
        INSERT INTO wake_cancellations
          (wakeId,canceledAt,requesterKind,requesterId,reasonKind,causalSourceKind,causalSourceId,
           outcomeKind,replacementWakeId,primaryWorkKind,primaryWorkId,workImpactKind,actionNeeded)
        VALUES (?1,10,?2,?3,?4,?5,?1,?6,?7,?8,?9,?10,0)
        """,
        [
          id,
          kind,
          requester,
          reason,
          source,
          outcome,
          if(outcome == "replacement", do: "replacement", else: nil),
          if(linked, do: "assignment", else: nil),
          if(linked, do: "fixture-assignment", else: nil),
          if(linked, do: "linked_work_open", else: "no_linked_work")
        ]
      )

      Txn.q(txn, "UPDATE wakes SET state='canceled',canceledAt=10 WHERE wakeId=?1", [id])
      :ok
    end)
  end

  defp rows(db, sql, args \\ []) do
    {:ok, result} = DB.query(db, sql, args)
    result
  end

  defp stamp(db), do: rows(db, "SELECT shape FROM schema_stamp") |> hd() |> hd()

  defp snapshot(db) do
    {rows(db, "SELECT type,name,sql FROM sqlite_master ORDER BY type,name"),
     rows(db, "SELECT * FROM schema_stamp"), rows(db, "SELECT * FROM rail_remedy_episodes"),
     rows(db, "SELECT * FROM wake_cancellations"), rows(db, "SELECT * FROM wakes")}
  end
end
