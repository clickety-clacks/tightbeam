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
      {"work_item.updated", %{"deliveryOwnerSessionKey" => "child"}},
      {"work_item.updated", %{"holders" => ["child"]}}
    ] do
      event = %{"class" => class, "payload" => payload}
      assert Hub.matches?(event, %{"sessionSubtree" => "root"}, {%{}, index})
      refute Hub.matches?(event, %{"sessionSubtree" => "other"}, {%{}, index})
    end
    index = SessionIndex.track(index, %{"resource" => "assignments", "payload" => %{"id" => "a", "holderKey" => "child"}})
    assert SessionIndex.matches?(index, %{"refs" => %{"assignmentId" => "a"}}, "root")
    refute SessionIndex.matches?(index, %{"class" => "lifecycle.boot"}, "root")
    refute Hub.matches?(notice("message.created", "child"), %{"sessionKey" => "root"}, {%{}, index})
    assert Hub.matches?(notice("message.created", "child"), %{}, {%{}, index})
    refute Hub.matches?(notice("message.created", "child"), %{"sessionSubtree" => "root", "classes" => ["turn."]}, {%{}, index})
  end

  test "canonical subjects exclude unrelated events even on shared work" do
    index = SessionIndex.put_parent(%SessionIndex{}, "child", "root")
    index = SessionIndex.track(index, %{"resource" => "assignments", "payload" => %{"id" => "a", "holderKey" => "unrelated", "openedBySession" => "child"}})
    index = SessionIndex.track(index, %{"resource" => "work-items", "payload" => %{"id" => "w", "deliveryOwnerSessionKey" => "child"}})
    for class <- ~w(turn.queued turn.started turn.ended message.created session.updated tool_call.started session_record_event.created) do
      event = %{"class" => class, "refs" => %{"sessionKey" => "unrelated", "assignmentId" => "a", "workItemId" => "w"}, "payload" => %{"createdBySession" => "child"}}
      refute Hub.matches?(event, %{"sessionSubtree" => "root"}, {%{}, index})
      assert Hub.matches?(put_in(event, ["refs", "sessionKey"], "child"), %{"sessionSubtree" => "root"}, {%{}, index})
    end
  end

  test "representative many-session many-subscription matching workload" do
    index = Enum.reduce(1..10_000, %SessionIndex{}, fn n, index ->
      SessionIndex.put_parent(index, "s#{n}", if(n <= 100, do: nil, else: "s#{div(n - 1, 10)}"))
    end)
    subscriptions = for n <- 1..200, do: %{"sessionSubtree" => "s#{rem(n, 100) + 1}"}
    notices = for n <- 1..2_000, do: notice("message.created", "s#{rem(n * 37, 10_000) + 1}")
    {micros, count} = :timer.tc(fn ->
      Enum.reduce(notices, 0, fn notice, total ->
        total + Enum.count(subscriptions, &Hub.matches?(notice, &1, {%{}, index}))
      end)
    end)
    assert count > 0
    IO.puts("SUBTREE_BENCH sessions=10000 subscriptions=200 events=2000 checks=400000 elapsed_us=#{micros} matched=#{count}")
  end

  defp notice(class, key), do: %{"class" => class, "refs" => %{"sessionKey" => key}, "payload" => %{}}
end
