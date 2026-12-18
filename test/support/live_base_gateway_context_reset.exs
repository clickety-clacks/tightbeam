defmodule GuardContextDoorbell do
  use GenServer
  def init(parent), do: {:ok, parent}

  def handle_call({:ensure_lane, key}, _from, parent) do
    send(parent, {:ensure_lane, key})
    {:reply, :ok, parent}
  end
end

defmodule GuardContextReset do
  import ExUnit.Assertions
  alias Tightbeam.{EventLog, Gateway, Ledger, Model, Org, Projection}
  alias Tightbeam.GatewayTurnFixture.{AdapterStub, CoordinatorStub}

  def run do
    Tightbeam.GuardGatewayFixture.run!(fn %{db: db, config: config} ->
      Org.create(db, %{
        session_key: "k1",
        display_name: "Main",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

      {:ok, lane} = GenServer.start_link(GuardContextDoorbell, self())
      {:ok, adapter} = AdapterStub.start_link(self())
      {:ok, coordinator} = CoordinatorStub.start_link({adapter, self()})

      try do
        {Tightbeam.LaneManager, lane_opts} =
          Gateway.children(config) |> Enum.find(&match?({Tightbeam.LaneManager, _}, &1))

        runner = Keyword.fetch!(lane_opts, :runner)

        # A pre-existing pointer the stub adapter refuses to load → the runner
        # must fall back AND put the memory-loss line on the wire.
        Org.append_pointer(db, "k1", "stale-harness-sid", "created")

        assert :appended =
                 Gateway.deliver_prompt("k1", "user:carla", "ping",
                   db: db,
                   lane_manager: lane,
                   device_id: "marker",
                   client_message_id: "c_marker"
                 )

        assert {:ok, turn} = Ledger.claim_next(db, "k1", "test")

        task = Task.async(fn -> runner.(Map.put(turn, :session_key, "k1")) end)

        try do
          assert_receive {:prompt_started, ^adapter}, 60_000
          send(adapter, :continue_prompt)
          assert {:ok, %{terminal_publish: publish, record_in_txn: record}} = Task.await(task)

          assert :ok =
                   Tightbeam.GatewayTurnFixture.commit_success!(db, turn, record)

          publish.("delivered")

          messages = Projection.list_after(db, "k1", nil, 100)

          assert Enum.map(messages, & &1.role) == ["user", "assistant", "assistant"]

          marker = Enum.find(messages, &(&1.sender == "process:tightbeam"))

          assert String.starts_with?(marker.content, "[context reset]\n")
          assert marker.message_type == "marker"
          assert marker.marker.kind == "session-restart"
          assert marker.marker.from == "stale-harness-sid"
          assert is_binary(marker.marker.to)

          assert Enum.map(Org.pointer_chain(db, "k1"), & &1.reason) == ["created", "fallback"]

          assert [%{kind: "pointer_fallback", subject: "k1"}] =
                   EventLog.lifecycle_events(db) |> Enum.filter(&(&1.kind == "pointer_fallback"))
        after
          Task.shutdown(task, :brutal_kill)
        end
      after
        # Unblock a failed controller's adapter before synchronous teardown.
        send(adapter, :continue_prompt)
        GenServer.stop(coordinator)
        GenServer.stop(adapter)
        GenServer.stop(lane)
      end
    end)
  end
end

GuardContextReset.run()
IO.puts("guarded-gateway-context-reset: ok")
