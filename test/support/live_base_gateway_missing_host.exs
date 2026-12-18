defmodule GuardMissingHost do
  import ExUnit.Assertions
  alias Tightbeam.{DB, Gateway, LaneManager, Model, Org, Projection}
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

      {:ok, adapter} = AdapterStub.start_link(self())
      {:ok, coordinator} = CoordinatorStub.start_link({adapter, self()})
      {:ok, registry} = Registry.start_link(keys: :unique, name: Tightbeam.LaneRegistry)
      {:ok, tasks} = Task.Supervisor.start_link()
      {:ok, lanes} = DynamicSupervisor.start_link(strategy: :one_for_one)

      {LaneManager, lane_opts} =
        Gateway.children(config) |> Enum.find(&match?({LaneManager, _}, &1))

      {:ok, manager} =
        LaneManager.start_link(
          db: db,
          lane_sup: lanes,
          task_sup: tasks,
          runner: Keyword.fetch!(lane_opts, :runner),
          terminal_publisher: Keyword.fetch!(lane_opts, :terminal_publisher),
          interval: 60_000,
          name: :guard_missing_host_manager
        )

      try do
        Org.set_host(db, "k1", "worker1")

        expected =
          "host worker1 is not configured for claude; run tightbeam assimilate <ssh-dest> " <>
            "--name worker1"

        assert :appended =
                 Gateway.deliver_prompt("k1", "user:carla", "try vanished host",
                   db: db,
                   lane_manager: manager,
                   device_id: "placement-refusal",
                   client_message_id: "c_placement_refusal"
                 )

        # The turn row records the refusal by name, and the chat transcript
        # carries it as the durable `[turn failed]` marker.
        assert {"failed", error} = await_terminal(db, "k1")
        assert error == expected

        assert Enum.any?(Projection.list_after(db, "k1", nil, 100), fn message ->
                 message.content ==
                   "[turn failed]\n\nThe agent could not answer the message above: " <> expected
               end)
      after
        GenServer.stop(manager)
        Supervisor.stop(lanes)
        Supervisor.stop(tasks)
        send(adapter, :continue_prompt)
        GenServer.stop(coordinator)
        GenServer.stop(adapter)
        Supervisor.stop(registry)
      end
    end)
  end

  defp await_terminal(db, session_key, remaining \\ 500) do
    {:ok, rows} =
      DB.query(db, "SELECT status, error, publishedAt FROM turns WHERE sessionKey = ?1", [
        session_key
      ])

    # publishedAt is stamped after the lane writes the terminal marker.
    case rows do
      [[status, error, published_at]]
      when status in ["delivered", "failed", "canceled"] and not is_nil(published_at) ->
        {status, error}

      _ when remaining > 0 ->
        Process.sleep(10)
        await_terminal(db, session_key, remaining - 1)

      _ ->
        flunk("turn never reached a published terminal state: #{inspect(rows)}")
    end
  end
end

GuardMissingHost.run()
IO.puts("guarded-gateway-missing-host: ok")
