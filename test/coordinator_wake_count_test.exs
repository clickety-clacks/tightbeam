defmodule Tightbeam.CoordinatorWakeCountTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{DB, Devices, Escalation, Schema}

  test "coordinator decision validation reads the linked notification prompt" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    owner = "fixture-owner"
    Devices.add_user(db, owner, true)

    assert {:ok, %{id: id}} =
             DB.transaction(db, fn txn ->
               Escalation.file_coordinator_hold_in_txn(
                 txn,
                 owner,
                 "fixture-hold",
                 "Continue?",
                 ["Wait"],
                 10
               )
             end)

    call = %{origin: "user:" <> owner, principal: {:user, owner}}
    rule = Map.put(call, :params, %{request_id: id, decision: "Wait"})
    assert %{id: ^id, status: "ruled"} = Escalation.operator_rule(db, rule)
    assert [%{id: ^id}] = Escalation.list(db, call, "ruled")

    notification =
      "Decision request #{id} was ruled. Read it with tightbeam decision-request --request #{id}."

    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,state,createdAt,conditionKind,conditionScope)
               VALUES('linked','synthetic','process:tightbeam','unrelated prompt',0,'pending',0,NULL,NULL)
               """,
               []
             )

    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO wake_triggers(wakeId,dueAt,conditionKind,conditionScope)
               VALUES('linked',0,'escalation-ruled',?1)
               """,
               [id]
             )

    assert {:ok, []} =
             DB.query(db, "INSERT INTO wake_messages(messageId,prompt) VALUES (1,?1)", [
               notification
             ])

    :ok =
      DB.execute(db, "INSERT INTO wake_message_links(wakeId,messageId) VALUES ('linked',1)")

    assert %{
             partial: true,
             decision_requests: [],
             omissions: [%{request_id: ^id, fields: ["raiserNotificationWake"]}]
           } = Escalation.list(db, call, "ruled")

    assert {:ok, []} =
             DB.query(db, "UPDATE wakes SET prompt=?1 WHERE wakeId='linked'", [notification])

    :ok = DB.execute(db, "UPDATE wake_messages SET prompt='unrelated prompt' WHERE messageId=1")
    assert [%{id: ^id}] = Escalation.list(db, call, "ruled")
  end
end
