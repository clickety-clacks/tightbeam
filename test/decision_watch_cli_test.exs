defmodule Tightbeam.DecisionWatchCLITest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Devices, Escalation, Gateway, Rules, Schema}
  alias Tightbeam.Firehose.Hub
  alias Tightbeam.Wire.Router

  test "local CLI discovery authenticates the owner without a selected session" do
    db = :decision_watch_cli_db
    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!({Hub, name: Hub})
    :ok = Schema.ensure_all(db)
    Devices.add_user(db, "reader", false)
    Devices.add_user(db, "other", false)

    base = Path.join(System.tmp_dir!(), "decision-watch-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    handlers = Gateway.handlers(%{db: db, base_dir: base, port: 0})
    Rules.load!(base, Map.keys(handlers))

    on_exit(fn ->
      File.rm_rf!(base)
      Rules.load!(base, [])
    end)

    credential = "tbc_synthetic_decision_watch"

    opts =
      Router.init(
        db: db,
        base_dir: base,
        handlers: handlers,
        cli_token: credential,
        firehose_hub: Hub
      )

    server =
      start_supervised!(
        {Bandit, plug: {Router, opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    File.write!(
      Path.join(base, "gateway.json"),
      JSON.encode!(%{port: port, cliToken: credential})
    )

    cli = Path.expand("../cli/target/release/tightbeam", __DIR__)

    env = [
      {~c"TIGHTBEAM_BASE_DIR", String.to_charlist(base)},
      {~c"TIGHTBEAM_URL", false},
      {~c"TIGHTBEAM_TOKEN", false}
    ]

    command = fn owner ->
      Port.open({:spawn_executable, cli}, [
        :binary,
        :exit_status,
        {:line, 8192},
        {:args, ["decision-watch", "--as-user", owner]},
        {:env, env},
        {:cd, base}
      ])
    end

    rejected = command.("missing")
    assert_receive {^rejected, {:exit_status, 1}}, 2_000
    refute_received {^rejected, {:data, _}}

    watcher = command.("reader")
    assert_receive {^watcher, {:data, {:eol, ready}}}, 2_000

    assert %{"type" => "subscription_ready", "subscriptionId" => "decision-watch"} =
             JSON.decode!(ready)

    file = fn owner ->
      DB.transaction(db, fn txn ->
        Escalation.file_coordinator_hold_in_txn(txn, owner, owner, "Proceed?", ["Yes"], 100)
      end)
    end

    assert {:ok, _} = file.("other")
    assert {:ok, request} = file.("reader")
    assert_receive {^watcher, {:data, {:eol, line}}}, 2_000

    assert %{
             "class" => "decision_request.changed",
             "refs" => %{"decisionRequestId" => id},
             "payload" => %{"kind" => "operator", "status" => "open"},
             "seq" => 1
           } = JSON.decode!(line)

    assert id == request.id
    refute String.contains?(line, credential)
    Port.close(watcher)
  end

  test "an unreachable gateway names the connection cause" do
    base = Path.join(System.tmp_dir!(), "decision-watch-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)

    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)

    File.write!(
      Path.join(base, "gateway.json"),
      JSON.encode!(%{port: port, cliToken: "tbc_synthetic_decision_watch"})
    )

    cli = Path.expand("../cli/target/release/tightbeam", __DIR__)

    watcher =
      Port.open({:spawn_executable, cli}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:args, ["decision-watch", "--as-user", "reader"]},
        {:env,
         [
           {~c"TIGHTBEAM_BASE_DIR", String.to_charlist(base)},
           {~c"TIGHTBEAM_URL", false},
           {~c"TIGHTBEAM_TOKEN", false}
         ]},
        {:cd, base}
      ])

    output = collect_output(watcher, "")
    assert output =~ "decision Firehose connection failed ("
    refute output =~ "tbc_synthetic_decision_watch"
  end

  defp collect_output(port, acc) do
    receive do
      {^port, {:data, data}} ->
        collect_output(port, acc <> data)

      {^port, {:exit_status, status}} ->
        assert status == 1
        acc
    after
      5_000 -> flunk("decision-watch did not exit: #{acc}")
    end
  end
end
