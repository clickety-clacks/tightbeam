defmodule GuardUnknownDefaultAdapterStub do
  use GenServer
  alias Tightbeam.Model

  def start_link(parent), do: GenServer.start_link(__MODULE__, parent)
  def init(parent), do: {:ok, parent}

  def handle_call({:new_session, model, _cwd, _mcp, _guidance}, _from, parent) do
    send(parent, {:unknown_new_session, model})
    {:reply, {:ok, "default-session"}, parent}
  end

  def handle_call(
        {:new_session, model, cwd, mcp, guidance, _request_timeout},
        from,
        parent
      ),
      do: handle_call({:new_session, model, cwd, mcp, guidance}, from, parent)

  def handle_call({:knows_session?, _sid}, _from, parent), do: {:reply, false, parent}

  def handle_call({:load_session, sid, model, _cwd, _mcp, _guidance}, _from, parent) do
    send(parent, {:unknown_load_lost, sid, model})
    {:reply, {:error, :session_lost}, parent}
  end

  def handle_call(
        {:load_session, sid, model, cwd, mcp, guidance, _request_timeout},
        from,
        parent
      ),
      do: handle_call({:load_session, sid, model, cwd, mcp, guidance}, from, parent)

  def handle_call({:current_model, "default-session"}, _from, parent) do
    send(parent, :default_model_captured)
    {:reply, {:ok, Model.new("harness-default")}, parent}
  end

  def handle_call({:prompt, "default-session", _prompt, _opts}, _from, parent) do
    send(parent, :default_session_prompted)
    {:reply, {:ok, %{text: "continued", stop_reason: "end_turn"}}, parent}
  end
end

ExUnit.start(autorun: false)

defmodule GuardUnknownDoorbell do
  use GenServer
  def init(parent), do: {:ok, parent}

  def handle_call({:ensure_lane, key}, _from, parent) do
    send(parent, {:ensure_lane, key})
    {:reply, :ok, parent}
  end
end

defmodule GuardUnknownDefault do
  import ExUnit.Assertions
  alias Tightbeam.{DB, Gateway, Ledger, Model, Org}
  alias Tightbeam.GatewayTurnFixture.CoordinatorStub
  alias GuardUnknownDefaultAdapterStub, as: AdapterStub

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

      {:ok, lane} = GenServer.start_link(GuardUnknownDoorbell, self())
      {:ok, adapter} = AdapterStub.start_link(self())
      {:ok, coordinator} = CoordinatorStub.start_link({adapter, self()})

      try do
        {Tightbeam.LaneManager, lane_opts} =
          Gateway.children(config) |> Enum.find(&match?({Tightbeam.LaneManager, _}, &1))

        runner = Keyword.fetch!(lane_opts, :runner)

        # Runtime legacy-null fixture only, after canonical admitted startup.
        Tightbeam.GuardGatewayFixture.make_model_unknown(db, "k1")

        assert :appended =
                 Gateway.deliver_prompt("k1", "user:carla", "use the default",
                   db: db,
                   lane_manager: lane,
                   client_message_id: "c_unknown_default"
                 )

        assert {:ok, turn} = Ledger.claim_next(db, "k1", "test")

        assert {:ok, %{terminal_publish: publish, record_in_txn: record}} =
                 runner.(Map.put(turn, :session_key, "k1"))

        assert :ok = Tightbeam.GatewayTurnFixture.commit_success!(db, turn, record)
        publish.("delivered")

        assert_receive {:unknown_new_session, nil}
        assert_receive :default_model_captured
        assert_receive :default_session_prompted
        assert Org.get(db, "k1").model == Model.new("harness-default")

        # The session/load-lost fallback consumes the same unknown value: it must
        # create without seeding, then capture the new harness default too.
        Tightbeam.GuardGatewayFixture.make_model_unknown(db, "k1")

        assert :appended =
                 Gateway.deliver_prompt("k1", "user:carla", "fall back to the default",
                   db: db,
                   lane_manager: lane,
                   client_message_id: "c_unknown_fallback"
                 )

        assert {:ok, fallback_turn} = Ledger.claim_next(db, "k1", "test")

        assert {:ok, %{terminal_publish: fallback_publish, record_in_txn: fallback_record}} =
                 runner.(Map.put(fallback_turn, :session_key, "k1"))

        assert :ok =
                 Tightbeam.GatewayTurnFixture.commit_success!(db, fallback_turn, fallback_record)

        fallback_publish.("delivered")

        assert_receive {:unknown_load_lost, "default-session", nil}
        assert_receive {:unknown_new_session, nil}
        assert_receive :default_model_captured
        assert_receive :default_session_prompted
        assert Org.get(db, "k1").model == Model.new("harness-default")
        assert Enum.map(Org.pointer_chain(db, "k1"), & &1.reason) == ["created", "fallback"]
      after
        GenServer.stop(coordinator)
        GenServer.stop(adapter)
        GenServer.stop(lane)
      end
    end)
  end
end

GuardUnknownDefault.run()
IO.puts("guarded-gateway-unknown-default: ok")
