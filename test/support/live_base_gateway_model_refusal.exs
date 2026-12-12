defmodule GuardModelRefusalDoorbell do
  use GenServer
  def init(parent), do: {:ok, parent}

  def handle_call({:ensure_lane, key}, _from, parent) do
    send(parent, {:ensure_lane, key})
    {:reply, :ok, parent}
  end
end

defmodule GuardModelRefusal do
  import ExUnit.Assertions
  alias Tightbeam.{DB, EventLog, Gateway, Ledger, Model, Org, Projection}
  alias Tightbeam.Acp.Adapter
  alias Tightbeam.GatewayTurnFixture.CoordinatorStub

  # The -32602 model-selection response is the same captured boundary used by
  # acp_adapter_test's model-invalid-params case. This peer stands in only for
  # the outside ACP process; Gateway, Adapter, Conn and health writes are real.
  @peer ~S"""
  const fs = require("node:fs");
  const readline = require("node:readline");
  const capture = process.argv[2];
  const send = (o) => process.stdout.write(JSON.stringify({jsonrpc: "2.0", ...o}) + "\n");
  const models = {};
  let next = 0;
  const options = (sid) => ({configOptions: [{id: "model", currentValue: models[sid]}]});
  readline.createInterface({input: process.stdin}).on("line", (line) => {
    const m = JSON.parse(line);
    if (!m.method) return;
    fs.appendFileSync(capture, JSON.stringify(m) + "\n");
    switch (m.method) {
      case "initialize": return send({id: m.id, result: {protocolVersion: 1}});
      case "session/new": {
        const sid = "model-session-" + (++next);
        models[sid] = "default";
        return send({id: m.id, result: {sessionId: sid, ...options(sid)}});
      }
      case "session/set_config_option": {
        if (m.params.configId === "model" && m.params.value === "synthetic-not-selectable") {
          return send({id: m.id, error: {code: -32602, message: "Invalid params"}});
        }
        if (m.params.configId === "model") models[m.params.sessionId] = m.params.value;
        return send({id: m.id, result: options(m.params.sessionId)});
      }
      case "session/prompt":
        send({method: "session/update", params: {sessionId: m.params.sessionId, update: {
          sessionUpdate: "agent_message_chunk", content: {type: "text", text: "RECOVERED"}
        }}});
        return send({id: m.id, result: {stopReason: "end_turn"}});
      default: return send({id: m.id, result: {}});
    }
  });
  """

  def run do
    Tightbeam.GuardGatewayFixture.run!(fn %{base: base, db: db, config: config} ->
      for {key, model} <- [
            {"source", "synthetic-not-selectable"},
            {"recovery", "synthetic-working"}
          ] do
        Org.create(db, %{
          session_key: key,
          display_name: key,
          owner_user_id: "carla",
          origin: "user:carla",
          archetype: "default",
          host: "testhost",
          harness: "claude",
          provider: "anthropic",
          model: Model.new(model)
        })
      end

      peer = Path.join(base, "model-peer.js")
      capture = Path.join(base, "model-requests.jsonl")
      File.write!(peer, @peer)
      File.write!(capture, "")
      node = System.find_executable("node") || flunk("node is required for the ACP peer")
      {:ok, lane} = GenServer.start_link(GuardModelRefusalDoorbell, self())

      {:ok, adapter} =
        Adapter.start_link(
          harness: :claude,
          cmd: [node, peer, capture],
          home: base,
          cwd: base,
          stderr_path: Path.join(base, "adapter-stderr.log")
        )

      {:ok, coordinator} = CoordinatorStub.start_link({adapter, self()})

      try do
        {Tightbeam.LaneManager, opts} =
          Gateway.children(config) |> Enum.find(&match?({Tightbeam.LaneManager, _}, &1))

        runner = Keyword.fetch!(opts, :runner)
        source = deliver!(db, lane, "source", "source-client", "SOURCE")

        assert {:error,
                %{
                  terminal: terminal,
                  reason: reason,
                  record_in_txn: record,
                  terminal_publish: publish
                }} =
                 runner.(Map.put(source, :session_key, "source"))

        assert_receive {:adapter_key, {:claude, "shared", "testhost"}}, 1_000
        refute_received {:adapter_key, _}
        assert terminal == "failed"
        assert reason =~ "Invalid params"

        assert {:ok, committed} =
                 DB.transaction(db, fn txn ->
                   assert Ledger.finish_in_txn(txn, source.seq, terminal, reason,
                            owner_lease: source.owner_lease
                          )

                   record.(txn)
                 end)

        if is_function(committed, 0), do: committed.()
        publish.(terminal)

        [failure] =
          EventLog.lifecycle_events(db)
          |> Enum.filter(&(&1.kind == "harness_turn_error" and &1.subject == "source"))

        assert %{
                 "stage" => "session",
                 "diagnostic" => %{
                   "operation" => "session/set_config_option",
                   "phase" => "model",
                   "reason" => %{"code" => -32602, "message" => "Invalid params"}
                 }
               } = JSON.decode!(failure.detail)

        [selection] =
          requests(capture)
          |> Enum.filter(fn m ->
            m["method"] == "session/set_config_option" and
              m["params"]["configId"] == "model" and
              m["params"]["value"] == "synthetic-not-selectable"
          end)

        refused_sid = selection["params"]["sessionId"]
        assert_no_source_replay!(db, source)
        refute Enum.any?(requests(capture), &(&1["method"] == "session/prompt"))

        recovery = deliver!(db, lane, "recovery", "recovery-client", "RECOVERY")

        assert {:ok, %{record_in_txn: success_record, terminal_publish: success_publish}} =
                 runner.(Map.put(recovery, :session_key, "recovery"))

        assert_receive {:adapter_key, {:claude, "shared", "testhost"}}, 1_000
        refute_received {:adapter_key, _}
        assert :ok = Tightbeam.GatewayTurnFixture.commit_success!(db, recovery, success_record)
        success_publish.("delivered")

        assert {:ok, [["delivered"]]} =
                 DB.query(db, "SELECT status FROM turns WHERE seq=?1", [recovery.seq])

        assert Enum.any?(Projection.list_after("recovery", nil, 20), fn message ->
                 message.role == "assistant" and message.content == "RECOVERED" and
                   message.reply_to_message_id == recovery.message_id
               end)

        prompts = Enum.filter(requests(capture), &(&1["method"] == "session/prompt"))
        assert [prompt] = prompts
        refute prompt["params"]["sessionId"] == refused_sid

        [working_selection] =
          requests(capture)
          |> Enum.filter(fn m ->
            m["method"] == "session/set_config_option" and
              m["params"]["configId"] == "model" and
              m["params"]["value"] == "synthetic-working"
          end)

        assert prompt["params"]["sessionId"] == working_selection["params"]["sessionId"]

        assert Enum.any?(
                 prompt["params"]["prompt"],
                 &String.contains?(&1["text"] || "", "RECOVERY")
               )

        assert_no_source_replay!(db, source)
      after
        GenServer.stop(coordinator)
        GenServer.stop(adapter)
        GenServer.stop(lane)
      end
    end)
  end

  defp deliver!(db, lane, key, client, text) do
    assert :appended =
             Gateway.deliver_prompt(key, "user:carla", text,
               db: db,
               conn_registry: Tightbeam.ConnRegistry,
               lane_manager: lane,
               device_id: "model-refusal",
               client_message_id: client
             )

    assert {:ok, turn} = Ledger.claim_next(db, key, "model-refusal-test")
    assert Projection.get(db, turn.message_id).client_message_id == client
    turn
  end

  defp assert_no_source_replay!(db, source) do
    assert {:ok, [[source.seq, "failed"]]} ==
             DB.query(db, "SELECT seq,status FROM turns WHERE sessionKey=?1 AND messageId=?2", [
               "source",
               source.message_id
             ])

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM health_redelivery_attempts WHERE sessionKey=?1 AND (sourceTurnSeq=?2 OR sourceMessageId=?3)",
               ["source", source.seq, source.message_id]
             )

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='prompt_dispatched'",
               [source.seq]
             )
  end

  defp requests(path),
    do: File.read!(path) |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
end

GuardModelRefusal.run()
IO.puts("guarded-gateway-model-refusal: ok")
