defmodule GuardErrorDoorbell do
  use GenServer
  def init(parent), do: {:ok, parent}

  def handle_call({:ensure_lane, key}, _from, parent) do
    send(parent, {:ensure_lane, key})
    {:reply, :ok, parent}
  end
end

defmodule GuardErrorMarkers do
  import ExUnit.Assertions
  alias Tightbeam.{DB, ErrorDiagnostic, EventLog, Gateway, Ledger, Model, Org, Projection}
  alias Tightbeam.GatewayTurnFixture.{AdapterStub, CoordinatorStub}

  def run do
    Tightbeam.GuardGatewayFixture.run!(fn %{base: base, db: db, config: config} ->
      input = Path.join(Path.dirname(base), "error-case.json") |> File.read!() |> JSON.decode!()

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

      {:ok, lane} = GenServer.start_link(GuardErrorDoorbell, self())
      setup_diagnosed? = input["mode"] == "setup_diagnosed"

      # A model refusal and option list reported by the adapter during setup.
      setup_refusal = %{
        "code" => -32603,
        "message" => "Internal error",
        "data" => %{"details" => "Invalid value for config option model: fable"}
      }

      offered_options = [%{"value" => "opus[1m]", "name" => "Opus 5.5"}]

      stub_arg =
        if setup_diagnosed?,
          do:
            {:new_session_reply,
             {:error,
              ErrorDiagnostic.diagnosed(
                setup_refusal,
                ErrorDiagnostic.from_reason(setup_refusal,
                  operation: "session/set_config_option",
                  phase: "model",
                  origin: "acp_adapter",
                  offered_options: offered_options
                )
              )}, self()},
          else: self()

      {:ok, adapter} = AdapterStub.start_link(stub_arg)
      {:ok, coordinator} = CoordinatorStub.start_link({adapter, self()})

      try do
        {Tightbeam.LaneManager, lane_opts} =
          Gateway.children(config) |> Enum.find(&match?({Tightbeam.LaneManager, _}, &1))

        runner = Keyword.fetch!(lane_opts, :runner)

        pre_dispatch? = input["mode"] == "pre_dispatch"

        prompt =
          cond do
            pre_dispatch? -> "fail before dispatch"
            setup_diagnosed? -> "never reaches the prompt"
            true -> "fail with " <> JSON.encode!(input["reason"])
          end

        assert :appended =
                 Gateway.deliver_prompt(
                   "k1",
                   "user:carla",
                   prompt,
                   db: db,
                   lane_manager: lane,
                   device_id: "failed",
                   client_message_id: "c_fail"
                 )

        assert {:ok, turn} = Ledger.claim_next(db, "k1", "test")

        assert {:error,
                %{reason: runner_reason, terminal_publish: publish, record_in_txn: record}} =
                 runner.(Map.put(turn, :session_key, "k1"))

        if pre_dispatch? do
          assert runner_reason == {:acp_request_not_dispatched, :closed}
        end

        # The turn carries the adapter's own refusal text through to the
        # failure marker when model selection fails during setup.
        if setup_diagnosed? do
          assert runner_reason == setup_refusal["data"]["details"]
        end

        assert {:ok, true} =
                 DB.transaction(db, fn txn ->
                   assert Ledger.finish_in_txn(txn, turn.seq, "failed", "boom",
                            owner_lease: turn.owner_lease
                          )

                   record.(txn)
                   true
                 end)

        publish.("failed")

        # EVERY failed turn speaks now. Adjudication used to route a failure into a
        # brief instead of the marker, so deleting the brief (2026-08-05) would have
        # left this class of failure with no channel at all — the "agent progress
        # interrupted, no reason given" observed in two failed turns.
        messages = Projection.list_after(db, "k1", nil, 100)

        {:ok, turn_rows} =
          DB.query(db, "SELECT status FROM turns WHERE sessionKey = ?1", ["k1"])

        turn_states = Enum.map(turn_rows, fn [status] -> status end)

        expected =
          cond do
            pre_dispatch? -> "{:acp_request_not_dispatched, :closed}"
            setup_diagnosed? -> runner_reason
            true -> input["expected"]
          end

        assert Enum.any?(messages, fn message ->
                 message.content ==
                   "[turn failed]\n\nThe agent could not answer the message above: " <> expected
               end)

        lifecycle =
          Enum.find(EventLog.lifecycle_events(db), fn event ->
            event.kind == "harness_turn_error" and event.subject == "k1"
          end)

        assert lifecycle

        assert "failed" in turn_states

        if setup_diagnosed? do
          assert %{
                   "stage" => "session",
                   "reason" => ^setup_refusal,
                   "diagnostic" => %{
                     "kind" => "jsonrpc_error",
                     "operation" => "session/set_config_option",
                     "phase" => "model",
                     "origin" => "acp_adapter",
                     "reason" => ^setup_refusal,
                     "offeredOptions" => ^offered_options
                   }
                 } = JSON.decode!(lifecycle.detail)
        end

        if pre_dispatch? do
          assert lifecycle.detail =~ "prompt"
          assert lifecycle.detail =~ "acp_request_not_dispatched"
          assert lifecycle.detail =~ "closed"

          refute Enum.any?(messages, fn message ->
                   message.role == "assistant" and
                     not String.starts_with?(message.content || "", "[turn failed]")
                 end)

          refute "delivered" in turn_states

          assert Enum.count(messages, fn message ->
                   String.starts_with?(message.content || "", "[turn failed]")
                 end) == 1
        end
      after
        GenServer.stop(coordinator)
        GenServer.stop(adapter)
        GenServer.stop(lane)
      end
    end)
  end
end

GuardErrorMarkers.run()
IO.puts("guarded-gateway-error-markers: ok")
