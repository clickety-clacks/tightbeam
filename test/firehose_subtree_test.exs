defmodule Tightbeam.Firehose.SubtreeTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Firehose.{Hub, SessionIndex}

  test "open subscriptions follow root, descendants, reparenting and retirement without DB reads" do
    hub = start_supervised!({Hub, name: nil})
    :ok = Hub.register(hub, self(), %{mode: :filtered, principal_kind: :observer})
    :ok = Hub.subscribe(hub, self(), "tree", %{"sessionSubtree" => "root"})

    for {key, parent} <- [{"root", nil}, {"child", "root"}, {"grandchild", "child"}] do
      GenServer.cast(hub, {:session_parent, key, parent})
    end

    for key <- ~w(root child grandchild unrelated) do
      Hub.publish(hub, notice("message.created", key))
    end

    assert Hub.sequence(hub, self()) == 3
    assert_receive {:firehose_notice, %{"refs" => %{"sessionKey" => "root"}}}
    assert_receive {:firehose_notice, %{"refs" => %{"sessionKey" => "child"}}}
    assert_receive {:firehose_notice, %{"refs" => %{"sessionKey" => "grandchild"}}}
    refute_received {:firehose_notice, _}

    GenServer.cast(hub, {:session_parent, "new", "grandchild"})
    Hub.publish(hub, notice("turn.started", "new"))
    Hub.publish(hub, notice("session.retired", "child"))
    Hub.publish(hub, notice("message.created", "grandchild"))
    assert Hub.sequence(hub, self()) == 6
    GenServer.cast(hub, {:session_parent, "child", "unrelated"})
    Hub.publish(hub, notice("message.created", "grandchild"))
    assert Hub.sequence(hub, self()) == 6
    GenServer.cast(hub, {:session_parent, "child", "root"})
    Hub.publish(hub, notice("message.created", "new"))
    assert Hub.sequence(hub, self()) == 7
  end

  test "resource participants and references scope assignments, decisions and work items" do
    index = SessionIndex.put_parent(%SessionIndex{}, "child", "root")

    for {class, payload} <- [
          {"assignment.opened", %{"holderKey" => "child"}},
          {"decision_request.opened", %{"raiserSessionKey" => "child"}},
          {"decision_request.updated", %{"currentExpecterSessionKey" => "child"}},
          {"work_item.updated", %{"createdBySession" => "child"}},
          {"work_item.updated", %{"holders" => ["child"]}}
        ] do
      event = %{"class" => class, "payload" => payload}
      assert Hub.matches?(event, %{"sessionSubtree" => "root"}, {%{}, index})
      refute Hub.matches?(event, %{"sessionSubtree" => "other"}, {%{}, index})
    end

    index = SessionIndex.put_resource(index, :assignments, "a", ["child"])

    assert SessionIndex.matches?(
             index,
             %{"class" => "assignment.changed", "refs" => %{"assignmentId" => "a"}},
             "root"
           )

    refute SessionIndex.matches?(index, %{"class" => "lifecycle.boot"}, "root")

    refute SessionIndex.matches?(
             index,
             %{"class" => "lifecycle.boot", "refs" => %{"assignmentId" => "a"}},
             "root"
           )

    index = SessionIndex.put_decision(index, "d", ["child"])

    assert SessionIndex.matches?(
             index,
             %{"class" => "decision_request.changed", "refs" => %{"decisionRequestId" => "d"}},
             "root"
           )

    refute Hub.matches?(
             notice("message.created", "child"),
             %{"sessionKey" => "root"},
             {%{}, index}
           )

    assert Hub.matches?(notice("message.created", "child"), %{}, {%{}, index})

    refute Hub.matches?(
             notice("message.created", "child"),
             %{"sessionSubtree" => "root", "classes" => ["turn."]},
             {%{}, index}
           )
  end

  test "canonical subjects exclude unrelated events even on shared work" do
    index = SessionIndex.put_parent(%SessionIndex{}, "child", "root")
    index = SessionIndex.put_resource(index, :assignments, "a", ["unrelated", "child"])
    index = SessionIndex.put_resource(index, :work_items, "w", ["child"])

    for class <-
          ~w(turn.queued turn.started turn.ended message.created transition.recorded session.updated tool_call.started session_record_event.created subagent_marker.appended wake.scheduled artifact.recorded) do
      event = %{
        "class" => class,
        "refs" => %{"sessionKey" => "unrelated", "assignmentId" => "a", "workItemId" => "w"},
        "payload" => %{"createdBySession" => "child"}
      }

      refute Hub.matches?(event, %{"sessionSubtree" => "root"}, {%{}, index})

      assert Hub.matches?(
               put_in(event, ["refs", "sessionKey"], "child"),
               %{"sessionSubtree" => "root"},
               {%{}, index}
             )
    end
  end

  @tag timeout: 120_000
  test "Hub fanout benchmark with deep lineage and a no-subtree baseline" do
    hub = start_supervised!({Hub, name: nil})

    index =
      Enum.reduce(1..10_000, %SessionIndex{}, fn n, index ->
        parent =
          cond do
            n == 1 -> nil
            n <= 64 -> "s#{n - 1}"
            true -> "s64"
          end

        GenServer.cast(hub, {:session_parent, "s#{n}", parent})
        SessionIndex.put_parent(index, "s#{n}", parent)
      end)

    assert SessionIndex.descendant?(index, "s10000", "s1")

    subscribers =
      for _ <- 1..128 do
        pid = spawn_link(fn -> drain() end)
        :ok = Hub.register(hub, pid, %{mode: :filtered, principal_kind: :observer})
        pid
      end

    on_exit(fn -> Enum.each(subscribers, &send(&1, :stop)) end)

    event = %{
      "class" => "message.created",
      "resource" => "messages",
      "op" => "append",
      "refs" => %{"sessionKey" => "s10000", "assignmentId" => "shared", "workItemId" => "shared"},
      "payload" => %{
        "id" => "message",
        "sessionKey" => "s10000",
        "role" => "assistant",
        "content" => String.duplicate("representative transcript content ", 32),
        "ts" => 1000
      }
    }

    for {mode, filters} <- [
          {"baseline", %{"classes" => ["message."]}},
          {"subtree-hit", %{"classes" => ["message."], "sessionSubtree" => "s1"}},
          {"subtree-miss", %{"classes" => ["message."], "sessionSubtree" => "other"}}
        ] do
      for pid <- subscribers, do: Hub.subscribe(hub, pid, "bench", filters)

      samples =
        for _ <- 1..500 do
          {micros, _} =
            :timer.tc(fn ->
              Hub.publish(hub, event)
              Hub.sequence(hub, self())
            end)

          micros
        end
        |> Enum.sort()

      IO.puts(
        "SUBTREE_FANOUT mode=#{mode} sessions=10000 subscribers=128 events=500 depth=65 p50_us=#{Enum.at(samples, 249)} p99_us=#{Enum.at(samples, 494)} total_us=#{Enum.sum(samples)}"
      )
    end

    Enum.each(subscribers, &send(&1, :stop))
  end

  @tag timeout: 120_000
  test "bootstrap timing and canonical attribution survive reload" do
    alias Tightbeam.DB
    db = start_supervised!({DB, name: nil, path: ":memory:"})
    # Minimal synthetic relational fixture exercises the production bootstrap
    # SQL, including its latest-edge resolvers, without transcript content.
    for sql <- [
          "CREATE TABLE sessions(sessionKey TEXT PRIMARY KEY, spawnedBy TEXT)",
          "CREATE TABLE session_reparent_events(eventSeq INTEGER PRIMARY KEY, childSessionKey TEXT, newCurrentParentSessionKey TEXT, createdAt INTEGER)",
          "CREATE INDEX rp_child ON session_reparent_events(childSessionKey,eventSeq)",
          "CREATE TABLE session_retirement_parent_moves(eventSeq INTEGER PRIMARY KEY, childSessionKey TEXT, newCurrentParentSessionKey TEXT, createdAt INTEGER)",
          "CREATE INDEX rm_child ON session_retirement_parent_moves(childSessionKey,eventSeq)",
          "CREATE TABLE assignments(id TEXT PRIMARY KEY, holderKey TEXT, openedBySession TEXT, closedBySession TEXT, workItemId TEXT, state TEXT, currentOpenerSessionKey TEXT)",
          "CREATE INDEX assignment_item ON assignments(workItemId,state)",
          "CREATE TABLE work_items(id TEXT PRIMARY KEY, deliveryOwnerSessionKey TEXT, createdBySession TEXT)",
          "CREATE TABLE decision_requests(id TEXT PRIMARY KEY, raiserSessionKey TEXT, expecterSessionKey TEXT, currentRaiserSessionKey TEXT, currentExpecterSessionKey TEXT, ruledViaSessionKey TEXT)"
        ],
        do: DB.query(db, sql)

    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        for n <- 1..10_000,
            do:
              DB.Txn.q(txn, "INSERT INTO sessions VALUES (?1,?2)", [
                "s#{n}",
                if(n == 1, do: nil, else: "s#{max(1, n - 1)}")
              ])

        DB.Txn.q(txn, "INSERT INTO assignments VALUES ('a','s2','s1',NULL,'w','open',NULL)")
        DB.Txn.q(txn, "INSERT INTO work_items VALUES ('w',NULL,'s1')")
        DB.Txn.q(txn, "INSERT INTO decision_requests VALUES ('d','s2',NULL,NULL,NULL,NULL)")
        :ok
      end)

    {micros, index} = :timer.tc(fn -> SessionIndex.load(db) end)

    IO.puts(
      "SUBTREE_BOOT sessions=10000 assignments=1 work_items=1 decisions=1 elapsed_us=#{micros}"
    )

    hub = start_supervised!({Hub, name: nil})

    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        SessionIndex.capture_in_txn(txn, "assignment.opened", %{id: "a"}, %{}, hub)
        SessionIndex.capture_in_txn(txn, "work_item.updated", %{id: "w"}, %{}, hub)

        DB.Txn.handoff(
          txn,
          hub,
          {:decision_participants, "d",
           SessionIndex.decision_participants(%{raiser_session_key: "s2"})}
        )

        :ok
      end)

    Hub.sequence(hub, self())
    live = :sys.get_state(hub).sessions
    assert index.assignments == live.assignments
    assert index.work_items == live.work_items
    assert index.decisions == live.decisions
  end

  defp drain do
    receive do
      :stop -> :ok
      _ -> drain()
    end
  end

  defp notice(class, key),
    do: %{"class" => class, "refs" => %{"sessionKey" => key}, "payload" => %{}}
end
