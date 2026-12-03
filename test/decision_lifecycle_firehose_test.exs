defmodule Tightbeam.DecisionLifecycleFirehoseTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Escalation, Schema}
  alias Tightbeam.Firehose.Hub

  test "only explicit authorized subscriptions receive committed coordinator transitions" do
    db = start_supervised!({DB, path: ":memory:", name: :decision_lifecycle_test_db})
    start_supervised!({Hub, name: Hub})
    :ok = Schema.ensure_all(db)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('owner',0,1),('other',0,1)"
      )

    :ok =
      Hub.register(Hub, self(), %{
        mode: :filtered,
        user_id: "owner",
        principal_kind: :user,
        principal_id: "owner"
      })

    :ok = Hub.subscribe(Hub, self(), "prefix", %{"classes" => ["decision_request."]})

    subscribe = fn socket, kind, user ->
      :ok =
        Hub.register(Hub, socket, %{
          mode: :filtered,
          user_id: user,
          principal_kind: kind,
          principal_id: user
        })

      :ok = Hub.subscribe(Hub, socket, "exact", %{"classes" => ["decision_request.changed"]})
    end

    for {kind, user} <- [{:user, "other"}, {:observer, nil}] do
      parent = self()

      socket =
        spawn(fn ->
          receive do
            message -> send(parent, {:unrelated, message})
          end
        end)

      on_exit(fn -> Process.exit(socket, :kill) end)
      subscribe.(socket, kind, user)
    end

    :ok = Hub.begin_subscribe(Hub, self(), "exact", %{"classes" => ["decision_request.changed"]})

    file = fn txn, episode ->
      Escalation.file_coordinator_hold_in_txn(txn, "owner", episode, "Continue?", ["Yes"], 10)
    end

    assert {:error, %RuntimeError{message: "rollback"}} =
             DB.transaction(db, fn txn ->
               file.(txn, "rollback")
               raise "rollback"
             end)

    assert {:ok, request} = DB.transaction(db, &file.(&1, "commit"))
    :ok = Hub.finish_subscribe(Hub, self(), "exact", [])

    request_id = request.id

    assert_receive {:firehose_notice,
                    %{
                      "class" => "decision_request.changed",
                      "subscriptionId" => "exact",
                      "refs" => %{"decisionRequestId" => ^request_id} = refs,
                      "payload" => %{
                        "kind" => "operator",
                        "status" => "open",
                        "sourceVersion" => version
                      }
                    }}

    assert map_size(refs) == 1

    assert %{row_version: ^version, status: "open"} =
             Escalation.get(db, %{principal: {:user, "owner"}, origin: "user:owner"}, request_id)

    assert nil ==
             Escalation.get(db, %{principal: {:user, "other"}, origin: "user:other"}, request_id)

    assert {:ok, _} =
             DB.transaction(db, &Escalation.withdraw_coordinator_hold_in_txn(&1, request_id))

    assert_receive {:firehose_notice,
                    %{
                      "class" => "decision_request.changed",
                      "subscriptionId" => "exact",
                      "refs" => %{"decisionRequestId" => ^request_id},
                      "payload" => %{"status" => "withdrawn", "sourceVersion" => next_version}
                    }}

    assert next_version > version

    assert {:ok, _} =
             DB.transaction(db, &Escalation.withdraw_coordinator_hold_in_txn(&1, request_id))

    refute_receive {:firehose_notice, _}
    refute_receive {:unrelated, _}
  end
end
