defmodule Tightbeam.AdapterCoordinatorTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.Acp.Adapter

  alias Tightbeam.{
    AdapterCoordinator,
    CommandEdge,
    DB,
    EventLog,
    Harness,
    HarnessProcess,
    HarnessProcessCensus
  }

  @process_helper Path.expand("../cli/target/release/tightbeam", __DIR__)

  @fake ~S"""
  const rl = require("node:readline").createInterface({ input: process.stdin });
  const send = (o) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...o }) + "\n");
  rl.on("line", (line) => {
    const m = JSON.parse(line);
    if (m.method === "initialize") send({ id: m.id, result: { protocolVersion: 1 } });
  });
  """

  defmodule DelayedDbProxy do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      {:ok,
       %{
         db: Keyword.fetch!(opts, :db),
         delay_ms: Keyword.fetch!(opts, :delay_ms),
         owner: Keyword.fetch!(opts, :owner),
         lock_holder: Keyword.get(opts, :lock_holder),
         release_lock_on_call: Keyword.get(opts, :release_lock_on_call),
         notify_result_on_call: Keyword.get(opts, :notify_result_on_call),
         calls: 0
       }}
    end

    @impl true
    def handle_call({:transaction_until, fun, deadline}, _from, state) do
      call = state.calls + 1

      if call == 2 do
        # Keep the synthetic delay inside the transaction's real deadline;
        # otherwise the proxy can keep sleeping after the coordinator's
        # bounded call has already expired.
        remaining_ms = max(deadline - System.monotonic_time(:millisecond), 0)
        Process.sleep(min(state.delay_ms, remaining_ms))
      end

      reply = Tightbeam.DB.transaction_until(state.db, fun, deadline)

      if call == state.notify_result_on_call do
        send(state.owner, {:delayed_db_proxy_result, call, reply})
      end

      if call == state.release_lock_on_call and is_pid(state.lock_holder) do
        send(state.lock_holder, :release_db_lock)
      end

      send(state.owner, {:delayed_db_proxy_done, call})
      {:reply, reply, %{state | calls: call}}
    end

    def handle_call(request, _from, state) do
      {:reply, GenServer.call(state.db, request), state}
    end
  end

  setup do
    db = :"coordinator_db_#{System.unique_integer([:positive])}"
    sup = :"adapter_sup_#{System.unique_integer([:positive])}"
    test_dir = Path.join(System.tmp_dir!(), "adapter-coordinator-#{test_nonce()}")
    File.mkdir_p!(test_dir)
    on_exit(fn -> File.rm_rf!(test_dir) end)
    start_supervised!({DB, path: ":memory:", name: db})
    # The whole schema, not just the events table: a death is now told to the
    # sessions it halted, so the coordinator reads `sessions` and `messages`.
    :ok = ensure_all_schemas(db)
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: sup})
    %{db: db, sup: sup, test_dir: test_dir}
  end

  for {provider, harness} <- [anthropic: :claude, openai: :codex] do
    test "#{provider} banked credential verification does not self-fence on a running adapter",
         ctx do
      host = Tightbeam.Placement.local_host_name()
      key = {unquote(harness), "shared", host}
      path = Path.join(ctx.test_dir, "verify-live.js")
      File.write!(path, @fake)

      coordinator =
        start_supervised!(
          {AdapterCoordinator,
           db: ctx.db,
           adapter_sup: ctx.sup,
           name: :credential_verify_live,
           adapter_context: fn _ -> [credential_kind: :subscription] end,
           adapter_opts: fn _, _ ->
             [
               harness: unquote(harness),
               cmd: [System.find_executable("node"), path],
               home: ctx.test_dir,
               cwd: ctx.test_dir,
               process_identity_dir: ctx.test_dir,
               process_helper: @process_helper
             ]
           end}
        )

      assert {:ok, pid, generation} = AdapterCoordinator.adapter_for(coordinator, key)
      assert HarnessProcess.fenced?(ctx.db, key)

      config = %{
        base_dir: ctx.test_dir,
        db: ctx.db,
        account_credential_transport: fn _, _ -> {:ok, %{status: 200}} end
      }

      assert :ok =
               Tightbeam.Credentials.verify_banked_credential(
                 config,
                 unquote(provider),
                 host,
                 :subscription
               )

      assert Process.alive?(pid)
      assert {:ok, ^pid, ^generation} = AdapterCoordinator.adapter_for(coordinator, key)
      assert length(HarnessProcess.list(ctx.db)) == 1
    end
  end

  test "all public checkout APIs wait for the live adapter instead of expiring" do
    source = File.read!("lib/tightbeam/adapter_coordinator.ex")
    assert source =~ "@adapter_readiness_timeout :infinity"
    assert length(Regex.scan(~r/GenServer\.call\([^\n]+:infinity\)/, source)) >= 3
  end

  test "a route park interrupts an in-flight prompt and closes every account adapter", ctx do
    :ok = Tightbeam.ProviderAccounts.ensure_schema(ctx.db)
    :ok = HarnessProcess.ensure_route_park_schema(ctx.db)
    path = Path.join(ctx.test_dir, "fake-acp.js")

    File.write!(
      path,
      @fake <>
        ~S"""
        const fs = require("node:fs");
        const path = require("node:path");
        rl.on("line", (line) => {
          const m = JSON.parse(line);
          if (m.method === "session/new") send({ id: m.id, result: { sessionId: "parked" } });
          if (m.method === "session/set_mode") send({ id: m.id, result: {} });
          if (m.method === "session/prompt") {
            fs.writeFileSync(path.join(__dirname, "prompt-received"), "received");
          }
        });
        """
    )

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir,
             process_identity_dir: ctx.test_dir,
             process_helper: @process_helper
           ]
         end,
         db: ctx.db,
         name: AdapterCoordinator}
      )

    shared = {:claude, "shared", "route-fixture"}
    other = {:claude, "acct_fixture", "route-fixture"}
    elsewhere = {:claude, "shared", "different-fixture"}
    assert {:ok, first, _} = AdapterCoordinator.adapter_for(coordinator, shared)
    assert {:ok, second, _} = AdapterCoordinator.adapter_for(coordinator, other)
    assert {:ok, separate, _} = AdapterCoordinator.adapter_for(coordinator, elsewhere)
    assert Enum.count(HarnessProcess.list(ctx.db), &is_nil(&1.resolved_at)) == 3

    assert {:ok, sid} = Adapter.new_session(first, nil, ctx.test_dir, [], "")

    prompt =
      Task.async(fn ->
        Adapter.prompt(first, sid, "wait for the route park", timeout: :infinity)
      end)

    assert wait_until(fn -> File.exists?(Path.join(ctx.test_dir, "prompt-received")) end, 1_000)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, &HarnessProcess.begin_route_park_in_txn(&1, shared))

    assert {:error, _reason} = Task.await(prompt)
    assert eventually(fn -> not Process.alive?(first) and not Process.alive?(second) end)

    assert eventually(fn ->
             HarnessProcess.unresolved_route_keys(ctx.db, :claude, "route-fixture") == []
           end)

    assert Process.alive?(separate)

    assert {:error, {:park_fenced, "claude:shared@route-fixture"}} =
             AdapterCoordinator.adapter_for(coordinator, other)

    assert {:ok, []} = HarnessProcess.reconcile_failed_parks(ctx.db)

    assert {:ok, [["claude:shared@route-fixture"]]} =
             DB.query(ctx.db, "SELECT adapterKey FROM harness_park_fences")
  end

  test "credential writer contention defers readiness without changing adapter health", ctx do
    alias Tightbeam.AccountWriter
    :ok = AccountWriter.ensure_schema(ctx.db)
    key = {:claude, "shared", "writer-fixture"}
    key_name = "claude:shared@writer-fixture"
    assert {:ok, {:ok, lease}} = AccountWriter.reserve(ctx.db, key_name)

    path = Path.join(ctx.test_dir, "fake-acp.js")
    lock = Tightbeam.Homes.account_writer_lock(ctx.test_dir)
    File.write!(path, @fake)
    File.mkdir_p!(Path.dirname(lock))
    owner = self()

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         name: :writer_wait_coordinator,
         adapter_sup: ctx.sup,
         db: ctx.db,
         readiness_timeout_ms: 2_000,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           send(owner, :preparing_writer_slot)

           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir,
             process_identity_dir: ctx.test_dir,
             process_helper: @process_helper,
             account_writer_lock: lock
           ]
         end}
      )

    checkout = Task.async(fn -> AdapterCoordinator.adapter_for(coordinator, key) end)
    assert_receive :preparing_writer_slot
    assert Task.yield(checkout, 150) == nil
    assert HarnessProcess.list(ctx.db) == []

    assert {:error, {:launch_refused, %{code: "credential_writer_busy"}}} = Task.await(checkout)
    assert %{failures: 0, circuit: :closed, pid: nil} = :sys.get_state(coordinator).adapters[key]

    checkout = Task.async(fn -> AdapterCoordinator.adapter_for(coordinator, key) end)
    assert_receive :preparing_writer_slot
    assert Task.yield(checkout, 150) == nil
    assert {:ok, true} = AccountWriter.settle(ctx.db, key_name, lease)
    assert {:ok, _pid, _generation} = Task.await(checkout)
    assert [_single_launch] = HarnessProcess.list(ctx.db)
  end

  test "ready adapter lookup never starts a cold adapter and returns the same ready generation",
       ctx do
    path = Path.join(ctx.test_dir, "ready-lookup.js")
    capture = Path.join(ctx.test_dir, "ready-lookup.jsonl")

    File.write!(path, """
    const fs = require("node:fs");
    const rl = require("node:readline").createInterface({ input: process.stdin });
    rl.on("line", (line) => {
      const message = JSON.parse(line);
      fs.appendFileSync(#{JSON.encode!(capture)}, JSON.stringify({ method: message.method }) + "\\n");
      if (message.method === "initialize") {
        process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: { protocolVersion: 1 } }) + "\\n");
      }
    });
    """)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir
           ]
         end,
         db: ctx.db,
         name: :ready_lookup_coordinator}
      )

    key = {:claude, "shared", "testhost"}
    assert {:error, :adapter_not_ready} = AdapterCoordinator.ready_adapter(coordinator, key)
    assert DynamicSupervisor.count_children(ctx.sup).active == 0
    refute File.exists?(capture)

    assert {:ok, adapter, generation} = AdapterCoordinator.adapter_for(coordinator, key)
    assert eventually(fn -> AdapterCoordinator.ready?(coordinator, key) end)
    assert {:ok, ^adapter, ^generation} = AdapterCoordinator.ready_adapter(coordinator, key)

    methods =
      capture
      |> File.read!()
      |> String.split("\\n", trim: true)
      |> Enum.map(&JSON.decode!(&1)["method"])

    assert methods == ["initialize"]
  end

  test "gateway turn checkout reuses an ordinary live adapter while initialize is pending", ctx do
    path = Path.join(ctx.test_dir, "slow-untracked.js")
    marker = Path.join(ctx.test_dir, "slow-untracked.initializing")

    File.write!(path, """
    const fs = require("node:fs");
    const rl = require("node:readline").createInterface({ input: process.stdin });
    rl.on("line", (line) => {
      const m = JSON.parse(line);
      if (m.method === "initialize") {
        fs.writeFileSync(#{JSON.encode!(marker)}, "pending");
      }
    });
    """)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir
           ]
         end,
         db: ctx.db,
         name: :ordinary_pending_untracked_coordinator}
      )

    key = {:claude, "shared", "testhost"}
    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    assert eventually(fn -> File.exists?(marker) end)
    refute AdapterCoordinator.ready?(coordinator, key)
    assert {:ok, ^adapter, 1} = AdapterCoordinator.adapter_for_turn(coordinator, key)
    assert DynamicSupervisor.count_children(ctx.sup).active == 1
  end

  test "gateway turn checkout reuses a tracked ordinary adapter during initialize", ctx do
    path = Path.join(ctx.test_dir, "slow-tracked.js")
    marker = Path.join(ctx.test_dir, "slow-tracked.initializing")

    File.write!(path, """
    const fs = require("node:fs");
    const rl = require("node:readline").createInterface({ input: process.stdin });
    rl.on("line", (line) => {
      const m = JSON.parse(line);
      if (m.method === "initialize") {
        fs.writeFileSync(#{JSON.encode!(marker)}, "pending");
      }
    });
    """)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir,
             stderr_path: Path.join(ctx.test_dir, "slow-tracked.stderr"),
             process_identity_dir: ctx.test_dir,
             process_helper: @process_helper
           ]
         end,
         db: ctx.db,
         name: :ordinary_pending_tracked_coordinator}
      )

    key = {:claude, "shared", "testhost"}
    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    assert eventually(fn -> File.exists?(marker) end)
    refute AdapterCoordinator.ready?(coordinator, key)

    assert [%{state: "running", resolved_at: nil}] =
             AdapterCoordinator.harness_processes(coordinator)

    assert {:ok, ^adapter, 1} = AdapterCoordinator.adapter_for_turn(coordinator, key)
    assert DynamicSupervisor.count_children(ctx.sup).active == 1
  end

  test "typed launch refusal is coalesced and never starts an adapter child", ctx do
    parent = self()
    refusal = %{code: "DIV-CURSOR-API-KEY-ONLY", message: "Cursor requires a banked API key"}

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           send(parent, :preflight)
           Process.sleep(25)
           {:error, refusal}
         end,
         db: ctx.db,
         name: :typed_refusal_coordinator}
      )

    key = {:cursor, "default", "testhost"}

    callers =
      for _ <- 1..3, do: Task.async(fn -> AdapterCoordinator.adapter_for(coordinator, key) end)

    assert Enum.map(callers, &Task.await/1) ==
             List.duplicate({:error, {:launch_refused, refusal}}, 3)

    assert_receive :preflight
    refute_receive :preflight
    assert DynamicSupervisor.count_children(ctx.sup).active == 0
  end

  test "generation readiness timeout flushes callers and ignores its late preflight", ctx do
    parent = self()

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           send(parent, {:preflight_waiting, self()})

           receive do
             :release -> [harness: :cursor]
           end
         end,
         db: ctx.db,
         name: :readiness_timeout_coordinator}
      )

    key = {:cursor, "default", "testhost"}
    caller = Task.async(fn -> AdapterCoordinator.adapter_for(coordinator, key) end)
    assert_receive {:preflight_waiting, task}

    state = :sys.get_state(coordinator)
    entry = state.adapters[key]

    send(
      coordinator,
      {:adapter_readiness_timeout, key, entry.generation, entry.readiness_token}
    )

    assert {:error, {:launch_refused, %{code: "adapter_readiness_timeout"}}} = Task.await(caller)

    refute Process.alive?(task)
    assert DynamicSupervisor.count_children(ctx.sup).active == 0
  end

  test "authoritative credential context replaces pending stale preflight", ctx do
    parent = self()

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [credential_kind: :subscription] end,
         adapter_opts: fn _, context ->
           send(parent, {:preflight_context, self(), context})

           if context[:credential_kind] == :subscription do
             receive do
               :release_stale -> :ok
             end
           end

           {:error, %{code: Atom.to_string(context[:credential_kind]), message: "context used"}}
         end,
         db: ctx.db,
         name: :authoritative_pending_coordinator}
      )

    key = {:cursor, "default", "testhost"}
    initial = Task.async(fn -> AdapterCoordinator.adapter_for(coordinator, key) end)
    assert_receive {:preflight_context, stale_task, [credential_kind: :subscription]}

    authoritative =
      Task.async(fn ->
        AdapterCoordinator.adapter_for(coordinator, key, credential_kind: :api_key)
      end)

    assert_receive {:preflight_context, _replacement_task, [credential_kind: :api_key]}
    refute Process.alive?(stale_task)

    expected = {:error, {:launch_refused, %{code: "api_key", message: "context used"}}}
    assert Task.await(initial) == expected
    assert Task.await(authoritative) == expected
  end

  test "authoritative replacement of a booting child settles its old launch and transfers both callers",
       ctx do
    slow = Path.join(ctx.test_dir, "slow_authoritative.js")
    fast = Path.join(ctx.test_dir, "fast_authoritative.js")

    File.write!(slow, """
    const rl = require("node:readline").createInterface({ input: process.stdin });
    const send = (o) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...o }) + "\\n");
    rl.on("line", (line) => {
      const m = JSON.parse(line);
      if (m.method === "initialize") setTimeout(() => send({ id: m.id, result: { protocolVersion: 1 } }), 10000);
    });
    """)

    File.write!(fast, @fake)
    parent = self()

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [credential_kind: :subscription] end,
         adapter_opts: fn _, context ->
           kind = context[:credential_kind]
           send(parent, {:authoritative_child_opts, kind})

           [
             harness: :claude,
             readiness_rendezvous: true,
             cmd: [System.find_executable("node"), if(kind == :api_key, do: fast, else: slow)],
             home: ctx.test_dir,
             cwd: ctx.test_dir,
             process_identity_dir: ctx.test_dir,
             process_helper: @process_helper
           ]
         end,
         db: ctx.db,
         name: :authoritative_child_replacement_coordinator}
      )

    key = {:claude, "shared", "testhost"}
    first = Task.async(fn -> AdapterCoordinator.adapter_for(coordinator, key) end)
    assert_receive {:authoritative_child_opts, :subscription}

    assert wait_until(fn ->
             match?(
               [%{state: "running", resolved_at: nil}],
               Tightbeam.HarnessProcess.list(ctx.db)
             )
           end)

    old = :sys.get_state(coordinator).adapters[key]
    assert is_pid(old.pid)
    assert is_reference(old.monitor)
    assert is_reference(old.readiness_token)

    second =
      Task.async(fn ->
        AdapterCoordinator.adapter_for(coordinator, key, credential_kind: :api_key)
      end)

    assert_receive {:authoritative_child_opts, :api_key}
    assert {:ok, replacement, 2} = Task.await(first, 5_000)
    assert {:ok, ^replacement, 2} = Task.await(second, 5_000)

    [current, replaced] = Tightbeam.HarnessProcess.list(ctx.db)
    assert current.state == "running"
    assert current.resolved_at == nil
    assert replaced.state == "exited"
    assert is_integer(replaced.resolved_at)

    current_entry = :sys.get_state(coordinator).adapters[key]
    assert current_entry.pid == replacement
    assert current_entry.generation == 2

    send(
      coordinator,
      {:adapter_readiness_timeout, key, old.generation, old.readiness_token}
    )

    send(coordinator, {:adapter_ready, key, old.pid, old.generation, old.readiness_token})

    send(
      coordinator,
      {:adapter_readiness_result, key, old.generation, old.readiness_token, self(),
       {:error, %{code: "stale"}}}
    )

    send(coordinator, {:DOWN, old.monitor, :process, old.pid, :killed})
    Process.sleep(20)

    after_stale = :sys.get_state(coordinator).adapters[key]
    assert after_stale.pid == replacement
    assert after_stale.generation == 2
    assert after_stale.ready

    assert Enum.map(Tightbeam.HarnessProcess.list(ctx.db), &{&1.state, &1.resolved_at}) ==
             [{"running", nil}, {"exited", replaced.resolved_at}]
  end

  test "coordinator shutdown reaps the live harness process group before its supervisor", ctx do
    script = Path.join(ctx.test_dir, "shutdown_reap.js")
    File.write!(script, @fake)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :claude,
             cmd: [System.find_executable("node"), script],
             home: ctx.test_dir,
             cwd: ctx.test_dir,
             process_identity_dir: ctx.test_dir,
             process_helper: @process_helper
           ]
         end,
         db: ctx.db,
         name: :shutdown_reap_coordinator}
      )

    key = {:claude, "shared", "testhost"}
    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    assert Process.alive?(adapter)

    assert wait_until(fn ->
             match?(
               [%{state: "running", resolved_at: nil}],
               Tightbeam.HarnessProcess.list(ctx.db)
             )
           end)

    assert :ok = GenServer.stop(coordinator, :shutdown, 30_000)
    assert DynamicSupervisor.count_children(ctx.sup).active == 0

    assert [%{state: "killed", resolved_at: resolved_at}] =
             Tightbeam.HarnessProcess.list(ctx.db)

    assert is_integer(resolved_at)
  end

  test "ordinary shutdown waits for a delayed park and settles it durably", ctx do
    script = Path.join(ctx.test_dir, "shutdown_delayed_park.js")
    File.write!(script, @fake)

    parent = self()

    runner = fn executable, args, _timeout ->
      if List.first(args) == "harness-group" do
        send(parent, {:park_waiting, self()})

        receive do
          :finish_park -> :ok
        end
      end

      System.cmd(executable, args, stderr_to_stdout: true)
    end

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :claude,
             cmd: [System.find_executable("node"), script],
             home: ctx.test_dir,
             cwd: ctx.test_dir,
             process_identity_dir: ctx.test_dir,
             process_helper: @process_helper
           ]
         end,
         db: ctx.db,
         harness_process_runner: runner,
         name: :shutdown_delayed_park_coordinator}
      )

    key = {:claude, "shared", "testhost"}
    assert {:ok, _adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)

    assert wait_until(fn ->
             match?([%{state: "running"}], HarnessProcess.list(ctx.db))
           end)

    stopper = Task.async(fn -> GenServer.stop(coordinator, :shutdown, :infinity) end)
    assert_receive {:park_waiting, park_task}, 10_000

    try do
      # The old ordinary shutdown budget was 30 seconds. The command remains
      # gated past that boundary, so an elapsed-time cutoff cannot pass.
      assert Task.yield(stopper, 31_000) == nil
      assert [%{state: "park_requested", resolved_at: nil}] = HarnessProcess.list(ctx.db)
    after
      send(park_task, :finish_park)
    end

    assert :ok = Task.await(stopper, 30_000)
    assert [%{state: "killed", resolved_at: resolved_at}] = HarnessProcess.list(ctx.db)
    assert is_integer(resolved_at)
    refute HarnessProcess.fenced?(ctx.db, key)
  end

  test "supervisor shutdown runs Cursor group cleanup through the dedicated launcher", ctx do
    parent = self()
    name = :supervised_cursor_cleanup_coordinator
    key = {:cursor, "default", "testhost"}
    script = Path.join(ctx.test_dir, "supervised_cursor_cleanup.js")
    File.write!(script, @fake)

    runner = fn executable, args, timeout ->
      if executable == "/usr/bin/sudo" do
        send(parent, {:cleanup_command, executable, args, timeout})
        {"", 0}
      else
        System.cmd(executable, args, stderr_to_stdout: true)
      end
    end

    {:ok, owner} =
      Supervisor.start_link(
        [
          {AdapterCoordinator,
           adapter_sup: ctx.sup,
           adapter_context: fn _ -> [] end,
           adapter_opts: fn _, _ ->
             [
               harness: :cursor,
               cmd: [System.find_executable("node"), script],
               home: ctx.test_dir,
               cwd: ctx.test_dir,
               process_identity_dir: ctx.test_dir,
               process_helper: @process_helper
             ]
           end,
           db: ctx.db,
           harness_process_runner: runner,
           name: name}
        ],
        strategy: :one_for_one
      )

    Process.unlink(owner)

    on_exit(fn -> if Process.alive?(owner), do: Supervisor.stop(owner) end)

    assert {:ok, _adapter, 1} = AdapterCoordinator.adapter_for(name, key)

    assert wait_until(fn ->
             match?([%{state: "running"}], Tightbeam.HarnessProcess.list(ctx.db))
           end)

    assert :ok = Supervisor.stop(owner, :shutdown, 30_000)

    # Identity capture probes the recorded process group through the same
    # launcher ("cursor-exec check"), so skip probe commands and assert on the
    # group cleanup itself.
    args = receive_cursor_cleanup_group_args()

    assert [
             "-n",
             "-H",
             "-u",
             "tightbeam-cursor",
             "--",
             "/usr/local/libexec/tightbeam-cursor-launcher",
             "cursor-exec",
             "group"
             | _identity_args
           ] = args

    assert [%{state: "killed", resolved_at: resolved_at}] =
             Tightbeam.HarnessProcess.list(ctx.db)

    assert is_integer(resolved_at)
  end

  test "hung readiness task times out, removes its child state, and flushes caller", ctx do
    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         readiness_timeout_ms: 30,
         adapter_context: fn _ -> Process.sleep(:infinity) end,
         adapter_opts: fn _, _ -> flunk("hung context reached adapter opts") end,
         db: ctx.db,
         name: :hung_readiness_coordinator}
      )

    assert {:error, {:launch_refused, %{code: "adapter_readiness_timeout"}}} =
             AdapterCoordinator.adapter_for(coordinator, {:cursor, "default", "testhost"})

    state = :sys.get_state(coordinator)
    entry = state.adapters[{:cursor, "default", "testhost"}]
    assert entry.pid == nil
    assert entry.readiness_task == nil
    assert entry.readiness_timer == nil
    assert entry.waiters == []
    assert DynamicSupervisor.count_children(ctx.sup).active == 0
  end

  test "caller cancellation removes its readiness waiter without extending the generation", ctx do
    parent = self()

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ ->
           send(parent, :context_blocked)
           Process.sleep(:infinity)
         end,
         adapter_opts: fn _, _ -> [] end,
         db: ctx.db,
         name: :caller_cancel_coordinator}
      )

    key = {:cursor, "default", "testhost"}
    caller = spawn(fn -> AdapterCoordinator.adapter_for(coordinator, key) end)
    assert_receive :context_blocked
    Process.exit(caller, :kill)

    assert wait_until(fn -> :sys.get_state(coordinator).adapters[key].waiters == [] end)
    entry = :sys.get_state(coordinator).adapters[key]
    assert entry.readiness_timer == nil
  end

  test "duplicate restart messages coalesce behind one generation readiness task", ctx do
    parent = self()

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ ->
           send(parent, {:restart_generation_preflight, self()})

           receive do
             :release -> []
           end
         end,
         adapter_opts: fn _, _ ->
           {:error, %{code: "bounded", message: "bounded test refusal"}}
         end,
         db: ctx.db,
         name: :restart_generation_coalescing_coordinator}
      )

    key = {:cursor, "default", "testhost"}
    caller = Task.async(fn -> AdapterCoordinator.adapter_for(coordinator, key) end)
    assert_receive {:restart_generation_preflight, task}
    generation = :sys.get_state(coordinator).adapters[key].generation

    send(coordinator, {:restart_adapter, key, generation})
    send(coordinator, {:restart_adapter, key, generation})
    _ = :sys.get_state(coordinator)
    refute_receive {:restart_generation_preflight, _}

    send(task, :release)

    assert {:error, {:launch_refused, %{code: "bounded"}}} = Task.await(caller)
  end

  test "rendezvous does not release checkout before a delayed valid ready signal", ctx do
    path = Path.join(ctx.test_dir, "slow_ready.js")

    File.write!(path, """
    const rl = require("node:readline").createInterface({ input: process.stdin });
    const send = (o) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...o }) + "\\n");
    rl.on("line", (line) => {
      const m = JSON.parse(line);
      if (m.method === "initialize") setTimeout(() => send({ id: m.id, result: { protocolVersion: 1 } }), 75);
    });
    """)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         readiness_timeout_ms: 500,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :cursor,
             readiness_rendezvous: true,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir
           ]
         end,
         db: ctx.db,
         name: :slow_valid_readiness_coordinator}
      )

    started = System.monotonic_time(:millisecond)

    assert {:ok, _pid, 1} =
             AdapterCoordinator.adapter_for(coordinator, {:cursor, "default", "testhost"})

    assert System.monotonic_time(:millisecond) - started >= 50
  end

  test "hung live rendezvous child is terminated through its supervisor at deadline", ctx do
    path = Path.join(ctx.test_dir, "never_ready.js")

    File.write!(
      path,
      "process.stdin.resume(); process.stdin.on('end', () => process.exit(0)); setInterval(() => {}, 1000);\n"
    )

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         readiness_timeout_ms: 75,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :cursor,
             readiness_rendezvous: true,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir
           ]
         end,
         db: ctx.db,
         name: :hung_child_readiness_coordinator}
      )

    assert {:error, {:launch_refused, %{code: "adapter_readiness_timeout"}}} =
             AdapterCoordinator.adapter_for(coordinator, {:cursor, "default", "testhost"})

    assert DynamicSupervisor.count_children(ctx.sup).active == 0
    Process.sleep(100)
  end

  test "authoritative same-context checkout waits for a pending Cursor rendezvous", ctx do
    path = Path.join(ctx.test_dir, "authoritative_never_ready.js")
    marker = Path.join(ctx.test_dir, "authoritative_never_ready.initializing")

    File.write!(path, """
    const fs = require("node:fs");
    const rl = require("node:readline").createInterface({ input: process.stdin });
    rl.on("line", (line) => {
      const m = JSON.parse(line);
      if (m.method === "initialize") fs.writeFileSync(#{JSON.encode!(marker)}, "pending");
    });
    """)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         readiness_timeout_ms: 200,
         adapter_context: fn _ -> [credential_kind: :api_key] end,
         adapter_opts: fn _, _ ->
           [
             harness: :cursor,
             readiness_rendezvous: true,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir
           ]
         end,
         db: ctx.db,
         name: :authoritative_pending_cursor_coordinator}
      )

    key = {:cursor, "default", "testhost"}
    ordinary = Task.async(fn -> AdapterCoordinator.adapter_for(coordinator, key) end)
    assert eventually(fn -> File.exists?(marker) end)
    refute AdapterCoordinator.ready?(coordinator, key)

    authoritative =
      Task.async(fn ->
        AdapterCoordinator.adapter_for(coordinator, key, credential_kind: :api_key)
      end)

    assert Task.yield(authoritative, 25) == nil

    expected =
      {:error,
       {:launch_refused,
        %{code: "adapter_readiness_timeout", message: "Adapter readiness timed out"}}}

    assert Task.await(ordinary, 500) == expected
    assert Task.await(authoritative, 500) == expected
    assert DynamicSupervisor.count_children(ctx.sup).active == 0
  end

  test "five consecutive boot failures open the circuit (async boot)", ctx do
    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         backoff_base_ms: 1,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [harness: :claude, cmd: [System.find_executable("false")], home: "/tmp", cwd: "/tmp"]
         end,
         db: ctx.db,
         name: :"coord_#{System.unique_integer([:positive])}"}
      )

    # Async boot: the first checkout hands out a pid whose boot then fails;
    # crashes count via :DOWN on the (fast) backoff clock until the circuit
    # opens and checkout fails fast.
    assert {:ok, _pid, _gen} =
             AdapterCoordinator.adapter_for(coordinator, {:claude, "default", "testhost"})

    # MEASURED 2026-07-29, this cascade timed directly on an idle 16-core mac with
    # only four test files running: 90, 99, 127, 2211, 2532 ms. Bimodal, and the
    # slow mode is not the nominal work — five `sh -c false` spawns plus a
    # 1,2,4,8,16ms backoff is the ~100ms cluster. The ~2.2s cluster is fork/exec
    # contention with the `node` spawns of sibling suites, so what this budget
    # actually races is process-spawn pressure from the rest of the run, which no
    # barrier here can remove. The old 200-try (2s) budget lost to it in 2 of 3
    # combined runs on an IDLE machine; CI is 4-core and busier.
    assert wait_until(
             fn ->
               match?(
                 %{"claude:default@testhost" => %{circuit: :open}},
                 AdapterCoordinator.health(coordinator)
               )
             end,
             1_500
           )

    # The refusal names why the circuit opened: its count and the last death,
    # attributed to the generation that died.
    assert {:error,
            {:diagnosed, :degraded,
             %{
               "kind" => "circuit_open",
               "origin" => "adapter_coordinator",
               "consecutiveFailures" => refused_after,
               "cause" => %{"generation" => died_generation} = cause
             }}} =
             AdapterCoordinator.adapter_for(coordinator, {:claude, "default", "testhost"})

    assert is_binary(cause["kind"])
    assert is_integer(died_generation) and died_generation >= 1

    assert %{"claude:default@testhost" => %{consecutive_failures: failures}} =
             AdapterCoordinator.health(coordinator)

    assert failures >= 5
    assert refused_after == failures
  end

  # THE INCIDENT TEST (2026-08-14). A latched circuit vetoed the credential
  # lifecycle's own start call, so an operator installing a WORKING credential
  # was refused by a verdict about the credential they were replacing -- and the
  # onboarding ceremony read that refusal as "this credential is bad". Recovery
  # required restarting the gateway to wipe the in-memory latch.
  #
  # SCOPE, stated so it is not read for more than it proves (Sol xhigh): this is
  # a coordinator-level ADMISSION regression. It proves the latched circuit no
  # longer refuses the authoritative caller, and that ordinary checkouts are
  # still refused. It does not exercise start_provider_runtime, credential
  # persistence, or eventual circuit closure -- the adapter command here is
  # `false` and never boots. The end-to-end proof is a live credential swap on a
  # real gateway, recorded in the e2e ledger.
  test "an open circuit does not refuse the credential lifecycle", ctx do
    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         backoff_base_ms: 1,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [harness: :claude, cmd: [System.find_executable("false")], home: "/tmp", cwd: "/tmp"]
         end,
         db: ctx.db,
         name: :"coord_#{System.unique_integer([:positive])}"}
      )

    key = {:claude, "default", "testhost"}

    # Drive the key into a latched circuit, exactly as an expired credential does.
    assert {:ok, _pid, _gen} = AdapterCoordinator.adapter_for(coordinator, key)

    assert wait_until(
             fn ->
               match?(
                 %{"claude:default@testhost" => %{circuit: :open}},
                 AdapterCoordinator.health(coordinator)
               )
             end,
             1_500
           )

    # An ordinary checkout is still refused -- the circuit keeps doing its real
    # job, which this change does not touch.
    assert {:error, {:diagnosed, :degraded, %{"kind" => "circuit_open"}}} =
             AdapterCoordinator.adapter_for(coordinator, key)

    # The credential lifecycle's call is NOT refused. Before the fix this
    # returned {:error, :degraded}, which is the entire deadlock.
    assert {:ok, _pid, _generation} =
             AdapterCoordinator.adapter_for(coordinator, key, credential_kind: :subscription)
  end

  test "adapter boot context is captured in the coordinator before lazy adapter opts", ctx do
    owner = self()

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn key ->
           send(owner, {:adapter_context, self(), key})
           [credential_kind: :subscription]
         end,
         adapter_opts: fn key, context ->
           send(owner, {:adapter_opts, self(), key, context})

           [
             harness: :claude,
             cmd: [System.find_executable("false")],
             home: "/tmp",
             cwd: "/tmp"
           ]
         end,
         db: ctx.db,
         name: :"coord_#{System.unique_integer([:positive])}"}
      )

    key = {:claude, "default", "testhost"}

    assert {:ok, adapter, _generation} = AdapterCoordinator.adapter_for(coordinator, key)

    assert_receive {:adapter_context, context_worker, ^key}
    refute context_worker == coordinator
    assert_receive {:adapter_opts, readiness_task, ^key, [credential_kind: :subscription]}
    refute readiness_task == adapter
  end

  test "context capture frees the coordinator mailbox for a lifecycle callback", ctx do
    owner = self()
    coordinator_slot = :atomics.new(1, signed: false)
    lifecycle_key = {:claude, "lifecycle", "testhost"}

    lifecycle = start_supervised!({Agent, fn -> nil end})

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn key ->
           coordinator = :persistent_term.get({__MODULE__, coordinator_slot})

           Agent.get(lifecycle, fn _ ->
             send(owner, {:capture_entered, self(), key})
             :ok = AdapterCoordinator.close_adapter(coordinator, lifecycle_key)
             [credential_kind: :subscription]
           end)
         end,
         adapter_opts: fn _, _ ->
           [harness: :claude, cmd: [System.find_executable("false")], home: "/tmp", cwd: "/tmp"]
         end,
         db: ctx.db,
         name: :"coord_#{System.unique_integer([:positive])}"}
      )

    :persistent_term.put({__MODULE__, coordinator_slot}, coordinator)
    on_exit(fn -> :persistent_term.erase({__MODULE__, coordinator_slot}) end)

    key = {:claude, "default", "testhost"}
    checkout = Task.async(fn -> AdapterCoordinator.adapter_for(coordinator, key) end)
    assert_receive {:capture_entered, worker, ^key}
    refute worker == coordinator
    assert {:ok, {:ok, _adapter, _generation}} = Task.yield(checkout, 500)
  end

  test "authoritative credential context replaces a live adapter with a different kind", ctx do
    path = Path.join(ctx.test_dir, "context_fake.js")
    File.write!(path, @fake)
    owner = self()

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [credential_kind: :subscription] end,
         adapter_opts: fn _, context ->
           send(owner, {:boot_context, self(), context})

           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir
           ]
         end,
         db: ctx.db,
         name: :"coord_#{System.unique_integer([:positive])}"}
      )

    key = {:claude, "default", "testhost"}
    assert {:ok, first, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    assert_receive {:boot_context, first_readiness, [credential_kind: :subscription]}
    refute first_readiness == first
    first_ref = Process.monitor(first)

    assert {:ok, second, 2} =
             AdapterCoordinator.adapter_for(coordinator, key, credential_kind: :api_key)

    refute second == first
    assert_receive {:DOWN, ^first_ref, :process, ^first, _reason}
    assert_receive {:boot_context, second_readiness, [credential_kind: :api_key]}
    refute second_readiness == second
  end

  test "failure circuit threshold uses application config", ctx do
    old_value = Application.get_env(:tightbeam, :adapter_failure_circuit)

    on_exit(fn ->
      if old_value,
        do: Application.put_env(:tightbeam, :adapter_failure_circuit, old_value),
        else: Application.delete_env(:tightbeam, :adapter_failure_circuit)
    end)

    Application.put_env(:tightbeam, :adapter_failure_circuit, 1)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         backoff_base_ms: 1_000,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [harness: :claude, cmd: [System.find_executable("false")], home: "/tmp", cwd: "/tmp"]
         end,
         db: ctx.db,
         name: :configured_failure_circuit}
      )

    assert {:ok, _pid, _generation} =
             AdapterCoordinator.adapter_for(coordinator, {:claude, "default", "testhost"})

    assert wait_until(fn ->
             match?(
               %{"claude:default@testhost" => %{circuit: :open, consecutive_failures: 1}},
               AdapterCoordinator.health(coordinator)
             )
           end)
  end

  test "an open circuit automatically retries and recovers after a successful boot", ctx do
    old_value = Application.get_env(:tightbeam, :adapter_failure_circuit)

    on_exit(fn ->
      if old_value,
        do: Application.put_env(:tightbeam, :adapter_failure_circuit, old_value),
        else: Application.delete_env(:tightbeam, :adapter_failure_circuit)
    end)

    Application.put_env(:tightbeam, :adapter_failure_circuit, 1)

    path = Path.join(ctx.test_dir, "circuit_recovery_fake.js")
    File.write!(path, @fake)

    owner = self()
    boot_attempt = :atomics.new(1, signed: false)

    # The timeout event is triggered explicitly below. Keep a generous
    # readiness deadline, then cancel the held retry's deadline before its
    # authoritative refusal replacement so that step cannot race the timer.
    coordinator =
      start_supervised!({
        AdapterCoordinator,
        adapter_sup: ctx.sup,
        backoff_base_ms: 250,
        readiness_timeout_ms: 300_000,
        adapter_context: fn _ -> [] end,
        adapter_opts: fn _, context ->
          attempt = :atomics.add_get(boot_attempt, 1, 1)

          cond do
            attempt == 1 ->
              [
                harness: :claude,
                cmd: [System.find_executable("false")],
                home: "/tmp",
                cwd: "/tmp"
              ]

            attempt == 2 ->
              send(owner, {:automatic_recovery_timeout_started, self(), context})
              Process.sleep(:infinity)

            attempt == 3 ->
              send(owner, {:automatic_recovery_preflight_exit_started, self(), context})

              receive do
                {:exit_automatic_recovery_preflight, pid} when pid == self() ->
                  exit(:simulated_preflight_exit)
              end

            attempt == 4 ->
              send(owner, {:automatic_recovery_pending_started, self(), context})
              Process.sleep(:infinity)

            attempt == 5 ->
              send(owner, {:automatic_recovery_refusal_started, self(), context})

              {:error,
               %{code: "temporary_refusal", message: "The launch refusal remains visible"}}

            true ->
              send(owner, {:automatic_recovery_boot_started, self(), context})

              receive do
                {:release_automatic_recovery_boot, pid} when pid == self() ->
                  [
                    harness: :claude,
                    cmd: [System.find_executable("node"), path],
                    home: ctx.test_dir,
                    cwd: ctx.test_dir
                  ]
              end
          end
        end,
        db: ctx.db,
        name: :circuit_latch_recovery_coordinator
      })

    key = {:claude, "default", "testhost"}
    assert {:ok, _first_adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)

    assert wait_until(fn ->
             match?(
               %{"claude:default@testhost" => %{circuit: :open, consecutive_failures: 1}},
               AdapterCoordinator.health(coordinator)
             )
           end)

    assert_receive {:automatic_recovery_timeout_started, timed_out_readiness_task, []}, 10_000
    assert is_pid(timed_out_readiness_task)

    timed_out_entry = :sys.get_state(coordinator).adapters[key]

    # Exercise the scheduled timeout handler without depending on the configured
    # wall-clock deadline. The next automatic preflight proves it re-armed restart.
    send(
      coordinator,
      {:adapter_readiness_timeout, key, timed_out_entry.generation,
       timed_out_entry.readiness_token}
    )

    assert_receive {:automatic_recovery_preflight_exit_started, exited_readiness_task, []}, 10_000
    assert is_pid(exited_readiness_task)

    timeout_recovery_entry = :sys.get_state(coordinator).adapters[key]
    assert timeout_recovery_entry.circuit == :open
    assert timeout_recovery_entry.failures == 2
    send(exited_readiness_task, {:exit_automatic_recovery_preflight, exited_readiness_task})

    assert_receive {:automatic_recovery_pending_started, pending_readiness_task, []}, 10_000
    assert is_pid(pending_readiness_task)

    down_recovery_entry = :sys.get_state(coordinator).adapters[key]
    assert down_recovery_entry.circuit == :open
    assert down_recovery_entry.failures == 3

    # Freeze the coordinator and cancel this intentionally held attempt's
    # readiness deadline before queuing the credential reset. The reset then
    # replaces the pending preflight in mailbox order, without racing a timer.
    :ok = :sys.suspend(coordinator)

    request =
      try do
        refusal_entry = :sys.get_state(coordinator).adapters[key]
        assert refusal_entry.readiness_task == pending_readiness_task
        remaining_timeout = Process.cancel_timer(refusal_entry.readiness_timer)
        assert is_integer(remaining_timeout) and remaining_timeout > 0

        :gen_server.send_request(
          coordinator,
          {:adapter_for, key, [credential_kind: :subscription]}
        )
      after
        :sys.resume(coordinator)
      end

    assert {:reply,
            {:error,
             {:launch_refused,
              %{code: "temporary_refusal", message: "The launch refusal remains visible"}}}} =
             :gen_server.wait_response(request, 10_000)

    assert_receive {:automatic_recovery_refusal_started, refusal_readiness_task,
                    [credential_kind: :subscription]},
                   10_000

    assert is_pid(refusal_readiness_task)

    # The next automatic attempt proves the explicit refusal re-armed restart.

    assert_receive {:automatic_recovery_boot_started, readiness_task, []}, 10_000

    recovery_entry = :sys.get_state(coordinator).adapters[key]
    assert recovery_entry.circuit == :open
    assert recovery_entry.failures == 4

    assert {:error, {:diagnosed, :degraded, %{"consecutiveFailures" => 4}}} =
             AdapterCoordinator.adapter_for(coordinator, key)

    send(readiness_task, {:release_automatic_recovery_boot, readiness_task})

    assert wait_until(fn ->
             match?(
               %{"claude:default@testhost" => %{circuit: :closed, consecutive_failures: 0}},
               AdapterCoordinator.health(coordinator)
             )
           end)

    assert :atomics.get(boot_attempt, 1) == 6
    assert AdapterCoordinator.ready?(coordinator, key)
    assert {:ok, _recovered_adapter, 4} = AdapterCoordinator.adapter_for(coordinator, key)
  end

  # What the coordinator itself says it is doing: {holding a slot, waiting for one}.
  # Kept as a pair rather than a total because the total is what an uncapped
  # coordinator can also produce — the queued half is the cap's only footprint.
  defp load_slot_split(coordinator, machine) do
    state = :sys.get_state(coordinator)
    active = Map.get(state.load_active, machine, %{})
    queue = Map.get(state.load_queue, machine, :queue.new())
    {map_size(active), :queue.len(queue)}
  end

  defp coordinator_generation(coordinator, key) do
    coordinator
    |> :sys.get_state()
    |> get_in([:adapters, key, :generation])
  end

  defp receive_cursor_cleanup_group_args do
    assert_receive {:cleanup_command, "/usr/bin/sudo", args, _timeout}

    if Enum.member?(args, "group") do
      args
    else
      receive_cursor_cleanup_group_args()
    end
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(10)
        wait_until(fun, tries - 1)
    end
  end

  defp test_nonce do
    12
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  test "harness OS-process death (acp_exit) kills the adapter — no silent wedge", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)
    stderr_path = Path.join(ctx.test_dir, "stderr.log")
    refute File.exists?(stderr_path)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir,
             stderr_path: stderr_path
           ]
         end,
         db: ctx.db,
         name: :"coordinator_#{System.unique_integer([:positive])}"}
      )

    assert {:ok, adapter, 1} =
             AdapterCoordinator.adapter_for(coordinator, {:claude, "default", "testhost"})

    assert is_pid(Tightbeam.Acp.Adapter.conn(adapter))
    ref = Process.monitor(adapter)
    File.write!(stderr_path, "adapter transport died: credential socket closed\n")
    send(adapter, {:acp_exit, 137})

    assert_receive {:DOWN, ^ref, :process, ^adapter,
                    {:adapter_fault,
                     %{
                       reason: {:acp_exit, 137},
                       stderr: "adapter transport died: credential socket closed"
                     }}},
                   2_000

    assert eventually(fn ->
             coordinator_generation(coordinator, {:claude, "default", "testhost"}) == 2
           end)

    assert [
             %{
               kind: "adapter_down",
               detail: detail
             }
           ] =
             ctx.db |> EventLog.lifecycle_events() |> Enum.filter(&(&1.kind == "adapter_down"))

    assert detail =~ "adapter transport died: credential socket closed"
  end

  test "an adapter killed inside the park window is still recorded as a death", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir
           ]
         end,
         db: ctx.db,
         name: :"coordinator_#{System.unique_integer([:positive])}"}
      )

    key = {:claude, "default", "testhost"}
    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    ref = Process.monitor(adapter)

    # Queue the close before the death, but let the adapter die before the
    # close worker starts. The coordinator's original monitor still supplies
    # the fault reason even though a new monitor could only report :noproc.
    :erlang.suspend_process(coordinator)
    :ok = AdapterCoordinator.request_close_adapter(coordinator, key)
    send(adapter, {:acp_exit, 137})
    assert_receive {:DOWN, ^ref, :process, ^adapter, _reason}, 2_000
    :erlang.resume_process(coordinator)

    assert eventually(fn ->
             ctx.db |> EventLog.lifecycle_events() |> Enum.any?(&(&1.kind == "adapter_down"))
           end)

    assert [%{kind: "adapter_down", detail: detail}] =
             ctx.db |> EventLog.lifecycle_events() |> Enum.filter(&(&1.kind == "adapter_down"))

    # The row says which state the adapter died in. A park that was ASKED for
    # and got :normal is not a death and stays unrecorded (the test below);
    # this one was killed while the park was in flight.
    assert detail =~ "parked=true"
    assert detail =~ "137"
  end

  test "a credential park that closes the adapter as asked reconciles gracefully", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir,
             stderr_path: Path.join(ctx.test_dir, "credential-park.stderr"),
             process_identity_dir: ctx.test_dir,
             process_helper: @process_helper
           ]
         end,
         db: ctx.db,
         name: :"coordinator_#{System.unique_integer([:positive])}"}
      )

    key = {:claude, "default", "testhost"}
    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    ref = Process.monitor(adapter)

    command = %CommandEdge.CredentialPark{
      provider: :anthropic,
      machine: "testhost",
      adapter_keys: [key],
      observed_at: System.system_time(:millisecond)
    }

    assert :ok = GenServer.call(coordinator, {:tightbeam_command, command})
    assert_receive {:DOWN, ^ref, :process, ^adapter, _reason}, 2_000

    assert [] = ctx.db |> EventLog.lifecycle_events() |> Enum.filter(&(&1.kind == "adapter_down"))
    assert [%{state: "closed_gracefully", resolved_at: resolved_at}] = HarnessProcess.list(ctx.db)
    assert is_integer(resolved_at)
  end

  @tag timeout: 5_000
  test "explicit finite shutdown uses the application's remaining deadline", ctx do
    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         db: ctx.db,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _key, _context -> [] end,
         shutdown_budget_ms: 2_000,
         name: :shared_shutdown_deadline_coordinator}
      )

    :persistent_term.put({Tightbeam.Application, :draining}, true)
    deadline = System.monotonic_time(:millisecond) + 200
    :persistent_term.put({Tightbeam.Application, :shutdown_deadline}, deadline)
    on_exit(fn -> :persistent_term.erase({Tightbeam.Application, :shutdown_deadline}) end)
    :ok = :sys.suspend(ctx.db)
    started = System.monotonic_time(:millisecond)

    try do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = GenServer.stop(coordinator, :shutdown, 2_000)
        end)

      assert System.monotonic_time(:millisecond) - started < 600
      assert log =~ "adapter shutdown"
      assert log =~ "deadline"
    after
      :sys.resume(ctx.db)
    end
  end

  test "normal shutdown waits for a definitive park result" do
    # The child_spec must read the configured option, not the module attribute:
    # a caller raising shutdown_budget_ms above the default would otherwise be
    # brutal-killed before its own internal deadline.
    assert AdapterCoordinator.child_spec([]).shutdown == :infinity
    assert AdapterCoordinator.child_spec(shutdown_budget_ms: 45_000).shutdown > 45_000
  end

  test "shutdown parks every adapter group under one supervisor budget", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)

    helper = Path.expand("../cli/target/release/tightbeam", __DIR__)
    slow_helper = Path.join(ctx.test_dir, "slow_harness_helper")

    File.write!(
      slow_helper,
      "#!/bin/sh\n" <>
        "if [ \"$1\" = \"harness-group\" ]; then sleep 2; fi\n" <>
        "exec #{helper} \"$@\"\n"
    )

    File.chmod!(slow_helper, 0o755)

    {:ok, coordinator} =
      AdapterCoordinator.start_link(
        adapter_sup: ctx.sup,
        adapter_context: fn _ -> [] end,
        adapter_opts: fn _, _ ->
          [
            harness: :claude,
            cmd: [System.find_executable("node"), path],
            home: ctx.test_dir,
            cwd: ctx.test_dir,
            process_helper: slow_helper,
            process_identity_dir: ctx.test_dir
          ]
        end,
        db: ctx.db,
        name: String.to_atom("shutdown_budget_coordinator_#{System.unique_integer([:positive])}")
      )

    Process.unlink(coordinator)
    on_exit(fn -> if Process.alive?(coordinator), do: GenServer.stop(coordinator, :shutdown) end)

    keys =
      for index <- 1..6 do
        {:claude, "shared", "shutdown-host-#{index}"}
      end

    for key <- keys do
      assert {:ok, _adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    end

    assert eventually(
             fn ->
               rows = HarnessProcess.list(ctx.db)
               length(rows) == length(keys) and Enum.all?(rows, &(&1.state == "running"))
             end,
             300
           )

    started_at = System.monotonic_time(:millisecond)
    assert :ok = GenServer.stop(coordinator, :shutdown, 30_000)
    elapsed_ms = System.monotonic_time(:millisecond) - started_at

    # Six two-second group commands must overlap. The old serial terminate/2
    # needed roughly twelve seconds and made later adapters miss the same
    # 30-second supervisor shutdown window as the adapter count grew.
    assert elapsed_ms < 8_000
    assert Enum.all?(HarnessProcess.list(ctx.db), &(&1.state == "killed"))
    assert Enum.all?(keys, &(not HarnessProcess.fenced?(ctx.db, &1)))

    refute Enum.any?(
             EventLog.lifecycle_events(ctx.db),
             &(&1.kind == "adapter_shutdown_cleanup_failed")
           )
  end

  test "forced shutdown exhaustion is recorded before the supervisor budget expires", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)

    helper = Path.expand("../cli/target/release/tightbeam", __DIR__)
    slow_helper = Path.join(ctx.test_dir, "slow_harness_helper")
    hung_command = Path.join(ctx.test_dir, "hung_command.js")

    # The group command blocks on stdin until the coordinator's cancellation
    # kills it, so no park can finish on its own and a successful park result
    # can never reach collection, however the helper and coordinator schedule.
    File.write!(hung_command, "process.stdin.resume();\n")

    # Only coordinator cancellation may release a hung command; the helper's
    # own command deadline must not turn it into an ordinary park failure.
    timeout_override = Application.fetch_env(:tightbeam, :harness_process_command_timeout_ms)
    Application.put_env(:tightbeam, :harness_process_command_timeout_ms, 120_000)

    on_exit(fn ->
      case timeout_override do
        {:ok, value} ->
          Application.put_env(:tightbeam, :harness_process_command_timeout_ms, value)

        :error ->
          Application.delete_env(:tightbeam, :harness_process_command_timeout_ms)
      end
    end)

    File.write!(
      slow_helper,
      "#!/bin/sh\n" <>
        "if [ \"$1\" = \"harness-group\" ]; then exec node #{hung_command}; fi\n" <>
        "exec #{helper} \"$@\"\n"
    )

    File.chmod!(slow_helper, 0o755)

    # Exhaustion comes from the park window, which a hung group command can
    # never finish inside. The settlement reserve is the window the durable
    # outcome must land INSIDE, so it keeps the production reserve rather
    # than a slice a loaded host can close.
    settlement_ms = 5_000
    park_window_ms = 1_000
    cancel_grace_ms = 100
    budget_ms = park_window_ms + cancel_grace_ms + settlement_ms

    {:ok, coordinator} =
      AdapterCoordinator.start_link(
        adapter_sup: ctx.sup,
        adapter_context: fn _ -> [] end,
        adapter_opts: fn _, _ ->
          [
            harness: :claude,
            cmd: [System.find_executable("node"), path],
            home: ctx.test_dir,
            cwd: ctx.test_dir,
            process_helper: slow_helper,
            process_identity_dir: ctx.test_dir
          ]
        end,
        db: ctx.db,
        shutdown_budget_ms: budget_ms,
        shutdown_settlement_budget_ms: settlement_ms,
        shutdown_cancel_grace_ms: cancel_grace_ms,
        name:
          String.to_atom("shutdown_exhaustion_coordinator_#{System.unique_integer([:positive])}")
      )

    Process.unlink(coordinator)
    on_exit(fn -> if Process.alive?(coordinator), do: GenServer.stop(coordinator, :shutdown) end)

    keys =
      for index <- 1..6 do
        {:claude, "shared", "shutdown-exhaustion-host-#{index}"}
      end

    # Adapter boot runs in its continue callback; a call into each adapter
    # returns only after that boot, including its running ledger row, is done.
    adapters =
      for key <- keys do
        assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
        assert %Tightbeam.Acp.Adapter{} = :sys.get_state(adapter, :infinity)
        adapter
      end

    rows = HarnessProcess.list(ctx.db)
    assert length(rows) == length(keys)
    assert Enum.all?(rows, &(&1.state == "running"))
    adapter_refs = Enum.map(adapters, &Process.monitor/1)

    supervisor_allowance_ms =
      AdapterCoordinator.child_spec(shutdown_budget_ms: budget_ms).shutdown

    started_at = System.monotonic_time(:millisecond)
    assert :ok = GenServer.stop(coordinator, :shutdown, supervisor_allowance_ms)
    elapsed_ms = System.monotonic_time(:millisecond) - started_at

    assert elapsed_ms < supervisor_allowance_ms

    rows = HarnessProcess.list(ctx.db)
    assert length(rows) == length(keys)
    assert Enum.all?(rows, &(&1.state == "kill_failed"))
    assert Enum.all?(rows, &(&1.last_error =~ "shutdown_budget_exhausted"))
    assert Enum.all?(keys, &HarnessProcess.fenced?(ctx.db, &1))

    assert length(
             Enum.filter(
               EventLog.lifecycle_events(ctx.db),
               &(&1.kind == "adapter_shutdown_cleanup_failed")
             )
           ) == length(keys)

    # Retirement kills every adapter; join those exits before the census.
    for ref <- adapter_refs do
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 30_000
    end

    # The forced path must cancel the port-owned helper as well as record the
    # durable cleanup failure. A Task kill alone can strand the shebang wrapper
    # on macOS, where suite teardown catches it as a leaked fixture process.
    # Every in-VM owner has now exited; OS reaping of the signalled processes
    # has no event to await, so this is a check-side wait only.
    assert eventually_within(
             fn -> HarnessProcessCensus.capture_for_root(ctx.test_dir).count == 0 end,
             30_000
           )
  end

  test "preparation exhaustion fences every adapter and records each outcome", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)
    helper = Path.expand("../cli/target/release/tightbeam", __DIR__)

    {:ok, coordinator} =
      AdapterCoordinator.start_link(
        adapter_sup: ctx.sup,
        adapter_context: fn _ -> [] end,
        adapter_opts: fn _, _ ->
          [
            harness: :claude,
            cmd: [System.find_executable("node"), path],
            home: ctx.test_dir,
            cwd: ctx.test_dir,
            process_identity_dir: ctx.test_dir,
            process_helper: helper
          ]
        end,
        db: ctx.db,
        shutdown_budget_ms: 1_500,
        shutdown_settlement_budget_ms: 500,
        name:
          String.to_atom("shutdown_preparation_coordinator_#{System.unique_integer([:positive])}")
      )

    Process.unlink(coordinator)
    on_exit(fn -> if Process.alive?(coordinator), do: GenServer.stop(coordinator, :shutdown) end)

    keys =
      for index <- 1..6 do
        {:claude, "shared", "shutdown-preparation-host-#{index}"}
      end

    for key <- keys do
      assert {:ok, _adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    end

    assert eventually(
             fn ->
               rows = HarnessProcess.list(ctx.db)
               length(rows) == length(keys) and Enum.all?(rows, &(&1.state == "running"))
             end,
             300
           )

    parent = self()

    blocker =
      Task.async(fn ->
        DB.transaction(ctx.db, fn _txn ->
          send(parent, {:shutdown_preparation_db_locked, self()})

          receive do
            :release_db_lock -> :ok
          end
        end)
      end)

    assert_receive {:shutdown_preparation_db_locked, db_owner}, 500

    # The prep transaction times out against the held DB owner. The proxy
    # releases that owner as soon as it observes the result, leaving the full
    # settlement reserve to commit one cleanup event per adapter.
    proxy =
      start_supervised!(
        {DelayedDbProxy,
         db: ctx.db,
         delay_ms: 0,
         owner: self(),
         lock_holder: db_owner,
         release_lock_on_call: 1,
         notify_result_on_call: 1}
      )

    :sys.replace_state(coordinator, fn state -> %{state | db: proxy} end)
    started_at = System.monotonic_time(:millisecond)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = GenServer.stop(coordinator, :shutdown, 5_000)
      end)

    elapsed_ms = System.monotonic_time(:millisecond) - started_at
    assert elapsed_ms < 2_000
    assert {:ok, :ok} = Task.await(blocker, 1_000)
    assert_received {:delayed_db_proxy_result, 1, {:error, %Tightbeam.DB.DeadlineExceeded{}}}

    assert log =~ "preparation unresolved"

    rows = HarnessProcess.list(ctx.db)
    assert length(rows) == length(keys)
    assert Enum.all?(rows, &(&1.state == "running"))
    assert Enum.all?(keys, &HarnessProcess.fenced?(ctx.db, &1))
    refute Enum.any?(keys, &HarnessProcess.parked?(ctx.db, &1))

    assert length(
             Enum.filter(
               EventLog.lifecycle_events(ctx.db),
               &(&1.kind == "adapter_shutdown_cleanup_failed")
             )
           ) == length(keys)

    assert eventually(
             fn -> HarnessProcessCensus.capture_for_root(ctx.test_dir).count == 0 end,
             300
           )
  end

  test "a zero shutdown budget reports unresolved settlement and retires adapters", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)
    helper = Path.expand("../cli/target/release/tightbeam", __DIR__)

    {:ok, coordinator} =
      AdapterCoordinator.start_link(
        adapter_sup: ctx.sup,
        adapter_context: fn _ -> [] end,
        adapter_opts: fn _, _ ->
          [
            harness: :claude,
            cmd: [System.find_executable("node"), path],
            home: ctx.test_dir,
            cwd: ctx.test_dir,
            process_identity_dir: ctx.test_dir,
            process_helper: helper
          ]
        end,
        db: ctx.db,
        # No phase has time to reach the DB. The coordinator must retain OTP's
        # :ok while logging that durable outcomes are unresolved.
        shutdown_budget_ms: 0,
        shutdown_settlement_budget_ms: 100,
        name:
          String.to_atom("shutdown_settlement_coordinator_#{System.unique_integer([:positive])}")
      )

    Process.unlink(coordinator)
    on_exit(fn -> if Process.alive?(coordinator), do: GenServer.stop(coordinator, :shutdown) end)

    keys =
      for index <- 1..6 do
        {:claude, "shared", "shutdown-settlement-host-#{index}"}
      end

    for key <- keys do
      assert {:ok, _adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    end

    assert eventually(
             fn ->
               rows = HarnessProcess.list(ctx.db)
               length(rows) == length(keys) and Enum.all?(rows, &(&1.state == "running"))
             end,
             300
           )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = GenServer.stop(coordinator, :shutdown, 5_000)
      end)

    assert log =~ "durable outcomes unresolved"
    rows = HarnessProcess.list(ctx.db)
    assert length(rows) == length(keys)
    assert Enum.all?(rows, &(&1.state == "running"))
    assert Enum.all?(keys, &HarnessProcess.fenced?(ctx.db, &1))
    refute Enum.any?(keys, &HarnessProcess.parked?(ctx.db, &1))

    assert [] =
             Enum.filter(
               EventLog.lifecycle_events(ctx.db),
               &(&1.kind == "adapter_shutdown_cleanup_failed")
             )

    assert eventually(
             fn -> HarnessProcessCensus.capture_for_root(ctx.test_dir).count == 0 end,
             300
           )
  end

  test "settlement overrun keeps fences and bounds adapter retirement", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)
    helper = Path.expand("../cli/target/release/tightbeam", __DIR__)

    {:ok, coordinator} =
      AdapterCoordinator.start_link(
        adapter_sup: ctx.sup,
        adapter_context: fn _ -> [] end,
        adapter_opts: fn _, _ ->
          [
            harness: :claude,
            cmd: [System.find_executable("node"), path],
            home: ctx.test_dir,
            cwd: ctx.test_dir,
            process_identity_dir: ctx.test_dir,
            process_helper: helper
          ]
        end,
        db: ctx.db,
        shutdown_budget_ms: 500,
        shutdown_settlement_budget_ms: 100,
        name:
          String.to_atom(
            "shutdown_settlement_overrun_coordinator_#{System.unique_integer([:positive])}"
          )
      )

    Process.unlink(coordinator)
    on_exit(fn -> if Process.alive?(coordinator), do: GenServer.stop(coordinator, :shutdown) end)

    keys =
      for index <- 1..6 do
        {:claude, "shared", "shutdown-settlement-overrun-host-#{index}"}
      end

    for key <- keys do
      assert {:ok, _adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    end

    assert eventually(
             fn ->
               rows = HarnessProcess.list(ctx.db)
               length(rows) == length(keys) and Enum.all?(rows, &(&1.state == "running"))
             end,
             300
           )

    proxy =
      start_supervised!({DelayedDbProxy, db: ctx.db, delay_ms: 500, owner: self()})

    :sys.replace_state(coordinator, fn state -> %{state | db: proxy} end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        started_at = System.monotonic_time(:millisecond)
        assert :ok = GenServer.stop(coordinator, :shutdown, 5_000)
        send(self(), {:shutdown_elapsed_ms, System.monotonic_time(:millisecond) - started_at})
      end)

    assert_received {:shutdown_elapsed_ms, elapsed_ms}
    assert elapsed_ms < 1_000
    assert_receive {:delayed_db_proxy_done, 2}, 1_000
    assert log =~ "durable outcomes unresolved"

    rows = HarnessProcess.list(ctx.db)
    assert length(rows) == length(keys)

    # NOT "all rows killed". Identity-bound signalling is fail-closed: when the
    # audit-token executable-version fence trips — the same process having exec'd
    # between capture and signal — it REFUSES and records kill_failed. That is a
    # correct outcome, not a failure, and demanding unconditional kills asserts a
    # contract the product does not promise. A V6 macOS run surrendered on
    # exactly that (`process changed executable identity during capture`,
    # harness_process/signal.rs:311-320, reached only after Handle::open had
    # already accepted exact start-time and pgid equality).
    #
    # What the product does promise, and what is asserted instead: every row
    # carries a truthful terminal outcome, and nothing is left alive.
    assert Enum.all?(rows, &(&1.state in ["killed", "kill_failed"]))

    for row <- rows, row.state == "kill_failed" do
      assert row.last_error not in [nil, ""],
             "a kill_failed row must say why it refused, not merely that it did"
    end

    assert Enum.all?(keys, &HarnessProcess.fenced?(ctx.db, &1))

    assert eventually(
             fn -> HarnessProcessCensus.capture_for_root(ctx.test_dir).count == 0 end,
             300
           )
  end

  test "real-clock retirement cutoff finishes 24 late entries within its configured budget",
       ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)

    helper = Path.expand("../cli/target/release/tightbeam", __DIR__)
    slow_helper = Path.join(ctx.test_dir, "slow_harness_helper")

    File.write!(
      slow_helper,
      "#!/bin/sh\n" <>
        "if [ \"$1\" = \"harness-group\" ]; then sleep 2; fi\n" <>
        "exec #{helper} \"$@\"\n"
    )

    File.chmod!(slow_helper, 0o755)

    # The cleanup owner. In the real tree this is Tightbeam.TurnTaskSupervisor,
    # which starts before the coordinator under rest_for_one and so outlives its
    # terminate/2; a standalone coordinator is given an equivalent owner here so
    # the same handoff path is exercised rather than the inline fallback.
    cleanup_owner =
      start_supervised!(
        {Task.Supervisor, name: :"shutdown_cutoff_cleanup_#{System.unique_integer([:positive])}"}
      )

    budget_ms = 1_200

    {:ok, coordinator} =
      AdapterCoordinator.start_link(
        adapter_sup: ctx.sup,
        adapter_context: fn _ -> [] end,
        adapter_opts: fn _, _ ->
          [
            harness: :claude,
            cmd: [System.find_executable("node"), path],
            home: ctx.test_dir,
            cwd: ctx.test_dir,
            process_helper: slow_helper,
            process_identity_dir: ctx.test_dir
          ]
        end,
        db: ctx.db,
        shutdown_budget_ms: budget_ms,
        shutdown_settlement_budget_ms: 500,
        # Zero grace pins this test to the late path by construction: the
        # cancel deadline collapses to the reserve boundary, every hung park is
        # force-killed with no cooperative wait, and retirement always enters
        # past settle_start. At the default grace the premise is a race against
        # the host's process-enumeration cost — deterministically lost on Linux,
        # where 24 parks answer the cooperative cancel well inside 100ms and
        # retirement runs early (0/24 late over 5 runs), and only incidentally
        # won on macOS (24/24 late in the measured runs).
        shutdown_cancel_grace_ms: 0,
        shutdown_cleanup_supervisor: cleanup_owner,
        name:
          String.to_atom(
            "shutdown_retirement_cutoff_coordinator_#{System.unique_integer([:positive])}"
          )
      )

    Process.unlink(coordinator)
    on_exit(fn -> if Process.alive?(coordinator), do: GenServer.stop(coordinator, :shutdown) end)

    # Cardinality is the point: the deadline guarantee must not degrade as the
    # retained-adapter count grows, and this also exceeds the 20-key log sample
    # cap so the aggregate line's remainder path is exercised under load.
    keys =
      for index <- 1..24 do
        {:claude, "shared", "shutdown-retirement-cutoff-host-#{index}"}
      end

    for key <- keys do
      assert {:ok, _adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    end

    assert eventually(
             fn ->
               rows = HarnessProcess.list(ctx.db)
               length(rows) == length(keys) and Enum.all?(rows, &(&1.state == "running"))
             end,
             300
           )

    # The cleanup now runs on its own owner AFTER terminate/2 returns, so its log
    # lands after GenServer.stop does. Waiting for the descendants to disappear
    # inside the capture is what makes that line observable here; measuring the
    # elapsed time before that wait is what keeps the deadline assertion honest.
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # Deliberately looser than the budget so an overrun fails on the elapsed
        # bound below with a real number, instead of exiting here on an ambiguous
        # caller timeout.
        started_at = System.monotonic_time()
        assert :ok = GenServer.stop(coordinator, :shutdown, 3_000)
        elapsed_native = System.monotonic_time() - started_at

        send(
          self(),
          {:shutdown_elapsed_ms, System.convert_time_unit(elapsed_native, :native, :millisecond)}
        )

        assert eventually(
                 fn -> HarnessProcessCensus.capture_for_root(ctx.test_dir).count == 0 end,
                 1_000
               )
      end)

    assert_received {:shutdown_elapsed_ms, elapsed_ms}

    # terminate/2 promises to complete within shutdown_budget_ms, and the V7
    # concern — a callback overrunning its own budget passing unnoticed — still
    # governs: the allowance below is measurement-scale, not phase-scale, so a
    # real overrun of the 500ms reserve still fails. Without the allowance the
    # bound's margin is negative by construction — it forbids what the code's
    # own contract permits and can fail on a quiet host on a scheduling hiccup.
    # Two costs land in elapsed_ms without being terminate's to spend:
    # DB.transaction_until grants
    # a final commit already in flight remaining + 50ms past the deadline rather
    # than abort a durable outcome (observed +8..22ms), and the measurement
    # starts before GenServer.stop dispatches, ahead of the callback's own clock
    # (observed +12..26ms under 4x CPU oversubscription). 100ms is ~3x the worst
    # observed sum of the two. This bound is a sanity check on the deadline
    # contract, not the regression detector: at the pre-fix base its catch rate
    # is platform-dependent — 0 of 8 loaded macOS runs (elapsed 853-1284ms)
    # versus 3 of 6 Linux runs (1320-1338ms). What caught the base defect on
    # both platforms is the row-state,
    # log-content and census oracles in the ordering case below, which this allowance leaves
    # untouched. With 24
    # retained adapters this also proves the bound does not degrade with
    # cardinality: the late entries' outcomes are decided before settlement, and
    # their cleanup is owned by someone else afterwards.
    observation_allowance_ms = 100

    assert elapsed_ms <= budget_ms + observation_allowance_ms,
           "shutdown took #{elapsed_ms}ms against a configured #{budget_ms}ms budget " <>
             "(+#{observation_allowance_ms}ms observation allowance) with " <>
             "#{length(keys)} retained adapters; the deadline guarantee did not hold"

    # The real-clock claim does not require settlement to finish in its reserve.
    # The ordering case below owns every durable row/fence/event assertion.
    assert log =~ "retirement late entry unresolved"
    assert HarnessProcessCensus.capture_for_root(ctx.test_dir).count == 0
  end

  test "retirement cutoff preserves late entries for the settlement reserve", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)

    helper = Path.expand("../cli/target/release/tightbeam", __DIR__)
    slow_helper = Path.join(ctx.test_dir, "slow_harness_helper")

    hung_command = Path.join(ctx.test_dir, "hung_command.js")
    helper_ready = Path.join(ctx.test_dir, "helper_ready")
    File.mkdir_p!(helper_ready)

    File.write!(hung_command, """
    process.stdin.resume();
    require("node:fs").writeFileSync(process.argv[2] + "/" + process.pid, "ready");
    """)

    timeout_override = Application.fetch_env(:tightbeam, :harness_process_command_timeout_ms)
    Application.put_env(:tightbeam, :harness_process_command_timeout_ms, 120_000)

    on_exit(fn ->
      case timeout_override do
        {:ok, value} ->
          Application.put_env(:tightbeam, :harness_process_command_timeout_ms, value)

        :error ->
          Application.delete_env(:tightbeam, :harness_process_command_timeout_ms)
      end
    end)

    File.write!(
      slow_helper,
      "#!/bin/sh\n" <>
        "if [ \"$1\" = \"harness-group\" ]; then exec node #{hung_command} #{helper_ready}; fi\n" <>
        "exec #{helper} \"$@\"\n"
    )

    File.chmod!(slow_helper, 0o755)

    # The cleanup owner. In the real tree this is Tightbeam.TurnTaskSupervisor,
    # which starts before the coordinator under rest_for_one and so outlives its
    # terminate/2; a standalone coordinator is given an equivalent owner here so
    # the same handoff path is exercised rather than the inline fallback.
    cleanup_owner =
      start_supervised!(
        {Task.Supervisor, name: :"shutdown_cutoff_cleanup_#{System.unique_integer([:positive])}"}
      )

    budget_ms = 60_000
    settlement_ms = 15_000
    owner = self()
    cleanup_gate = make_ref()
    filter_id = :"retirement_cleanup_gate_#{System.unique_integer([:positive])}"

    # Primary filters run in the process issuing the log. Hold the actual late
    # cleanup here until terminate/2 has returned; slow cleanup must never become
    # a dependency of shutdown, regardless of adapter count or scheduler speed.
    :ok =
      :logger.add_primary_filter(
        filter_id,
        {fn event, _extra ->
           case event do
             %{msg: {:string, message}} ->
               if String.starts_with?(
                    IO.iodata_to_binary(message),
                    "adapter shutdown retirement late entry unresolved before deadline for "
                  ) do
                 owner_ref = Process.monitor(owner)
                 send(owner, {:late_cleanup_blocked, cleanup_gate, self()})

                 receive do
                   {:release_late_cleanup, ^cleanup_gate} -> :ok
                   {:DOWN, ^owner_ref, :process, ^owner, _reason} -> :ok
                 end

                 Process.demonitor(owner_ref, [:flush])
               end

             _ ->
               :ok
           end

           event
         end, nil}
      )

    on_exit(fn -> :logger.remove_primary_filter(filter_id) end)

    clock = fn
      :start ->
        now = System.monotonic_time(:millisecond)
        Process.put(:retirement_cutoff_start, now)
        send(owner, {:shutdown_started, now})
        now

      :park_wait ->
        # Freeze before the first yield until every park helper is blocked.
        # No wall-clock delay determines which results reach retirement.
        {:monitors, monitors} = Process.info(self(), :monitors)
        send(owner, {:park_tasks_started, self(), monitors})

        receive do
          :expire_parking -> :ok
        end

        Process.get(:retirement_cutoff_start) + budget_ms - settlement_ms

      phase when phase in [:cancel, :cancel_wait, :retire] ->
        now = Process.get(:retirement_cutoff_start) + budget_ms - settlement_ms
        if phase == :retire, do: send(owner, {:retirement_cutoff, now})
        now

      _phase ->
        Process.get(:retirement_cutoff_start)
    end

    {:ok, coordinator} =
      AdapterCoordinator.start_link(
        adapter_sup: ctx.sup,
        adapter_context: fn _ -> [] end,
        adapter_opts: fn _, _ ->
          [
            harness: :claude,
            cmd: [System.find_executable("node"), path],
            home: ctx.test_dir,
            cwd: ctx.test_dir,
            process_helper: slow_helper,
            process_identity_dir: ctx.test_dir
          ]
        end,
        db: ctx.db,
        shutdown_budget_ms: budget_ms,
        shutdown_settlement_budget_ms: settlement_ms,
        # Expire parking and cancellation exactly at the reserve boundary.
        # Retirement must defer cleanup and persist all 24 unresolved outcomes.
        shutdown_cancel_grace_ms: 0,
        shutdown_clock: clock,
        shutdown_cleanup_supervisor: cleanup_owner,
        name:
          String.to_atom(
            "shutdown_retirement_cutoff_coordinator_#{System.unique_integer([:positive])}"
          )
      )

    Process.unlink(coordinator)

    on_exit(fn ->
      if Process.alive?(coordinator) do
        send(coordinator, :expire_parking)
        GenServer.stop(coordinator, :shutdown, :infinity)
      end
    end)

    # Cardinality is the point: the deadline guarantee must not degrade as the
    # retained-adapter count grows, and this also exceeds the 20-key log sample
    # cap so the aggregate line's remainder path is exercised under load.
    keys =
      for index <- 1..24 do
        {:claude, "shared", "shutdown-retirement-cutoff-host-#{index}"}
      end

    adapters =
      for key <- keys do
        assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
        assert %Tightbeam.Acp.Adapter{} = :sys.get_state(adapter, :infinity)
        adapter
      end

    rows = HarnessProcess.list(ctx.db)
    assert length(rows) == length(keys)
    assert Enum.all?(rows, &(&1.state == "running"))
    adapter_refs = Enum.map(adapters, &Process.monitor/1)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        stop = Task.async(fn -> GenServer.stop(coordinator, :shutdown, :infinity) end)
        assert_receive {:park_tasks_started, ^coordinator, monitors}, 30_000
        park_tasks = for {:process, pid} <- monitors, pid not in adapters, do: pid
        assert length(park_tasks) == length(keys)
        assert eventually(fn -> length(File.ls!(helper_ready)) == length(keys) end, 3_000)
        send(coordinator, :expire_parking)
        assert_receive {:late_cleanup_blocked, ^cleanup_gate, cleanup_pid}, 30_000
        cleanup_ref = Process.monitor(cleanup_pid)

        try do
          refute cleanup_pid == coordinator,
                 "late cleanup must run outside terminate/2 even when its logger blocks"

          assert :ok = Task.await(stop, :infinity)
          refute Process.alive?(coordinator)
          assert Process.alive?(cleanup_pid)

          # Settlement must precede this deliberately stalled cleanup as well.
          settled = HarnessProcess.list(ctx.db)
          assert length(settled) == length(keys)
          assert Enum.all?(settled, &(&1.state == "kill_failed"))
          assert Enum.all?(settled, &(&1.last_error =~ "shutdown_retirement_unresolved"))
        after
          send(cleanup_pid, {:release_late_cleanup, cleanup_gate})
        end

        assert_receive {:DOWN, ^cleanup_ref, :process, ^cleanup_pid, :normal}, 30_000

        # The clock puts retirement at the reserve boundary, within the total
        # budget. Settlement and the asynchronous cleanup must still complete;
        # the unchanged row, log and census assertions detect skipped work.
        assert_received {:retirement_cutoff, retirement_at}
        assert_received {:shutdown_started, started_at}
        assert retirement_at - started_at == budget_ms - settlement_ms

        # Join cleanup before ending capture: descendant disappearance alone
        # does not prove the cleanup task has emitted its aggregate log.
        for pid <- Task.Supervisor.children(cleanup_owner) do
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 30_000
        end

        for ref <- adapter_refs do
          assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 30_000
        end

        assert eventually(
                 fn -> HarnessProcessCensus.capture_for_root(ctx.test_dir).count == 0 end,
                 1_000
               )
      end)

    assert log =~ "retirement late entry unresolved"

    # 24 late entries against a 20-key sample cap, so the aggregate line must
    # name 24 and account for the 4 it did not list. Asserted rather than left to
    # a comment, because an unbounded log line on this path is the thing the cap
    # exists to prevent.
    assert log =~ "for #{length(keys)} adapter(s)"
    assert log =~ "and #{length(keys) - 20} more"

    # Durable unresolved outcomes: truthful per row, and fenced.
    rows = HarnessProcess.list(ctx.db)
    assert length(rows) == length(keys)
    assert Enum.all?(rows, &(&1.state == "kill_failed"))
    assert Enum.all?(rows, &(&1.last_error =~ "shutdown_retirement_unresolved"))
    assert Enum.all?(keys, &HarnessProcess.fenced?(ctx.db, &1))

    failures =
      Enum.filter(
        EventLog.lifecycle_events(ctx.db),
        &(&1.kind == "adapter_shutdown_cleanup_failed")
      )

    assert length(failures) == length(keys)
    assert Enum.all?(failures, &String.contains?(&1.detail, "shutdown_retirement_unresolved"))

    # No surviving live descendant — asserted inside the capture above, and again
    # here so the guarantee is stated where it is read.
    assert HarnessProcessCensus.capture_for_root(ctx.test_dir).count == 0
  end

  # The companion to the retirement-cutoff test above: the same 24 hung parks,
  # but with phase ordering controlled by a logical deadline clock. It pins
  # the non-late half of the contract, which no other test
  # distinguishes: the forced-exhaustion test earlier in this file matches
  # "shutdown_budget_exhausted" as a substring, and the late path's
  # {:shutdown_retirement_unresolved, :shutdown_budget_exhausted} satisfies
  # that too, so only the refutations here tell the two paths apart.
  test "cancel grace answered in time settles hung parks as plain budget exhaustion", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)

    helper = Path.expand("../cli/target/release/tightbeam", __DIR__)
    slow_helper = Path.join(ctx.test_dir, "slow_harness_helper")
    hung_command = Path.join(ctx.test_dir, "hung_command.js")
    helper_ready = Path.join(ctx.test_dir, "helper_ready")
    File.mkdir_p!(helper_ready)

    File.write!(hung_command, """
    process.stdin.resume();
    require("node:fs").writeFileSync(process.argv[2] + "/" + process.pid, "ready");
    """)

    # Only coordinator cancellation may release a hung command. A finite helper
    # deadline could otherwise finish tasks while we install monitors/tracing.
    timeout_override = Application.fetch_env(:tightbeam, :harness_process_command_timeout_ms)
    Application.put_env(:tightbeam, :harness_process_command_timeout_ms, 120_000)

    on_exit(fn ->
      case timeout_override do
        {:ok, value} ->
          Application.put_env(:tightbeam, :harness_process_command_timeout_ms, value)

        :error ->
          Application.delete_env(:tightbeam, :harness_process_command_timeout_ms)
      end
    end)

    File.write!(
      slow_helper,
      "#!/bin/sh\n" <>
        "if [ \"$1\" = \"harness-group\" ]; then exec node #{hung_command} #{helper_ready}; fi\n" <>
        "exec #{helper} \"$@\"\n"
    )

    File.chmod!(slow_helper, 0o755)

    cleanup_owner =
      start_supervised!(
        {Task.Supervisor, name: :"shutdown_grace_cleanup_#{System.unique_integer([:positive])}"}
      )

    owner = self()

    clock = fn
      :start ->
        now = System.monotonic_time(:millisecond)
        Process.put(:cancel_grace_clock_start, now)
        now

      :park_wait ->
        # All tasks exist before the first yield. Let the test monitor them
        # before expiring parking; cancellation must complete normally, rather
        # than merely getting the same ledger result through brutal kills.
        unless Process.get(:cancel_grace_parking_expired, false) do
          {:monitors, monitors} = Process.info(self(), :monitors)
          send(owner, {:park_tasks_started, self(), monitors})

          receive do
            :expire_parking -> Process.put(:cancel_grace_parking_expired, true)
          end
        end

        Process.get(:cancel_grace_clock_start) + 15_000

      phase when phase in [:cancel, :cancel_wait, :retire] ->
        Process.get(:cancel_grace_clock_start) + 15_000

      _phase ->
        Process.get(:cancel_grace_clock_start)
    end

    {:ok, coordinator} =
      AdapterCoordinator.start_link(
        adapter_sup: ctx.sup,
        adapter_context: fn _ -> [] end,
        adapter_opts: fn _, _ ->
          [
            harness: :claude,
            cmd: [System.find_executable("node"), path],
            home: ctx.test_dir,
            cwd: ctx.test_dir,
            process_helper: slow_helper,
            process_identity_dir: ctx.test_dir
          ]
        end,
        db: ctx.db,
        shutdown_budget_ms: 60_000,
        shutdown_settlement_budget_ms: 15_000,
        shutdown_cancel_grace_ms: 30_000,
        shutdown_clock: clock,
        shutdown_cleanup_supervisor: cleanup_owner,
        name:
          String.to_atom(
            "shutdown_grace_settled_coordinator_#{System.unique_integer([:positive])}"
          )
      )

    Process.unlink(coordinator)

    on_exit(fn ->
      if Process.alive?(coordinator) do
        send(coordinator, :expire_parking)
        GenServer.stop(coordinator, :shutdown, 30_000)
      end
    end)

    keys =
      for index <- 1..24 do
        {:claude, "shared", "shutdown-grace-settled-host-#{index}"}
      end

    adapters =
      for key <- keys do
        assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
        adapter
      end

    assert eventually(
             fn ->
               rows = HarnessProcess.list(ctx.db)
               length(rows) == length(keys) and Enum.all?(rows, &(&1.state == "running"))
             end,
             300
           )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        stop = Task.async(fn -> GenServer.stop(coordinator, :shutdown, 30_000) end)
        assert_receive {:park_tasks_started, ^coordinator, monitors}, 30_000

        park_tasks = for {:process, pid} <- monitors, pid not in adapters, do: pid
        assert length(park_tasks) == length(keys)
        # Each marker is written after that helper has armed its stdin wait.
        # With command expiry disabled no task can finish during this barrier.
        assert eventually(fn -> length(File.ls!(helper_ready)) == length(keys) end, 3_000)
        refs = Enum.map(park_tasks, &Process.monitor/1)
        for pid <- park_tasks, do: :erlang.trace(pid, true, [:receive, {:tracer, self()}])
        send(coordinator, :expire_parking)

        for pid <- park_tasks do
          assert_receive {:trace, ^pid, :receive, {:tightbeam_shutdown_cancel, ^coordinator}},
                         30_000
        end

        for ref <- refs do
          assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 30_000
        end

        assert :ok = Task.await(stop, 30_000)

        assert eventually(
                 fn -> HarnessProcessCensus.capture_for_root(ctx.test_dir).count == 0 end,
                 1_000
               )
      end)

    # The discriminator: retirement ran before the reserve boundary, so the
    # late-entry machinery never engaged.
    refute log =~ "retirement late entry unresolved"

    # Every hung park settled durably as plain budget exhaustion — truthful
    # rows, fenced, no unresolved marker anywhere.
    rows = HarnessProcess.list(ctx.db)
    assert length(rows) == length(keys)
    assert Enum.all?(rows, &(&1.state == "kill_failed"))
    assert Enum.all?(rows, &(&1.last_error =~ "shutdown_budget_exhausted"))
    refute Enum.any?(rows, &(&1.last_error =~ "shutdown_retirement_unresolved"))
    assert Enum.all?(keys, &HarnessProcess.fenced?(ctx.db, &1))

    failures =
      Enum.filter(
        EventLog.lifecycle_events(ctx.db),
        &(&1.kind == "adapter_shutdown_cleanup_failed")
      )

    assert length(failures) == length(keys)
    assert Enum.all?(failures, &String.contains?(&1.detail, "shutdown_budget_exhausted"))
    refute Enum.any?(failures, &String.contains?(&1.detail, "shutdown_retirement_unresolved"))

    assert HarnessProcessCensus.capture_for_root(ctx.test_dir).count == 0
  end

  test "Application.stop keeps cleanup failure evidence when OTP returns ok", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)
    helper = Path.expand("../cli/target/release/tightbeam", __DIR__)

    {:ok, coordinator} =
      AdapterCoordinator.start_link(
        adapter_sup: ctx.sup,
        adapter_context: fn _ -> [] end,
        adapter_opts: fn _, _ ->
          [
            harness: :claude,
            cmd: [System.find_executable("node"), path],
            home: ctx.test_dir,
            cwd: ctx.test_dir,
            process_identity_dir: ctx.test_dir,
            process_helper: helper
          ]
        end,
        db: ctx.db,
        name: String.to_atom("shutdown_failure_coordinator_#{System.unique_integer([:positive])}")
      )

    Process.unlink(coordinator)
    key = {:claude, "shared", "shutdown-failure-host"}
    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)

    # Identity capture runs in handle_continue; finish boot before corrupting its evidence.
    assert %Tightbeam.Acp.Adapter{} = :sys.get_state(adapter, :infinity)

    assert eventually(fn -> match?([%{state: "running"}], HarnessProcess.list(ctx.db)) end)
    [%{identity_path: identity_path}] = HarnessProcess.list(ctx.db)
    File.write!(identity_path, "identity was corrupted before application stop\n")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        # OTP's supervisor/application shutdown path ignores terminate/2's
        # return value. The truthful contract is therefore :ok plus durable
        # kill_failed and lifecycle evidence for the operator.
        assert :ok = GenServer.stop(coordinator, :shutdown, 30_000)
      end)

    assert [%{state: "kill_failed", last_error: last_error}] = HarnessProcess.list(ctx.db)
    assert last_error =~ "identity"
    assert HarnessProcess.fenced?(ctx.db, key)

    assert [%{kind: "adapter_shutdown_cleanup_failed", subject: subject, detail: detail}] =
             Enum.filter(
               EventLog.lifecycle_events(ctx.db),
               &(&1.kind == "adapter_shutdown_cleanup_failed")
             )

    assert subject == AdapterCoordinator.key_name(key)
    assert detail =~ "kill_failed"
    assert log =~ "adapter shutdown cleanup failed"
  end

  test "an adapter dying with a draining gateway is lifecycle, not an [error]", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir
           ]
         end,
         db: ctx.db,
         name: :"coordinator_#{System.unique_integer([:positive])}"}
      )

    assert {:ok, adapter, 1} =
             AdapterCoordinator.adapter_for(coordinator, {:claude, "default", "testhost"})

    assert is_pid(Tightbeam.Acp.Adapter.conn(adapter))
    ref = Process.monitor(adapter)

    :persistent_term.put({Tightbeam.Application, :draining}, true)
    on_exit(fn -> :persistent_term.erase({Tightbeam.Application, :draining}) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(adapter, {:acp_exit, 255})

        # {:shutdown, reason} is the demotion: OTP emits no crash report for a
        # shutdown tuple, and the wrapped reason still reaches the coordinator's
        # adapter_down row. A spontaneous death (the test above) keeps the bare
        # fault reason and with it the [error] report.
        assert_receive {:DOWN, ^ref, :process, ^adapter, {:shutdown, {:acp_exit, 255}}}, 2_000
      end)

    refute log =~ "[error]"
    assert log =~ "adapter exited with the draining gateway"
  end

  test "adapter death bumps generation and records lifecycle", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir
           ]
         end,
         db: ctx.db,
         name: :"coordinator_#{System.unique_integer([:positive])}"}
      )

    assert {:ok, adapter, 1} =
             AdapterCoordinator.adapter_for(coordinator, {:claude, "default", "testhost"})

    Process.exit(adapter, :kill)

    assert eventually(fn ->
             coordinator_generation(coordinator, {:claude, "default", "testhost"}) == 2
           end)

    assert [%{kind: "adapter_down", subject: "claude:default@testhost"}] =
             EventLog.lifecycle_events(ctx.db)
  end

  test "a slow adapter close leaves other keys available for checkout", ctx do
    coordinator = start_fake_coordinator(ctx, :independent_close_coordinator, :pi)
    key_a = Harness.session_adapter_key(Harness.Pi, "first", "testhost")
    key_b = Harness.session_adapter_key(Harness.Pi, "second", "testhost")

    assert {:ok, adapter_a, 1} = AdapterCoordinator.adapter_for(coordinator, key_a)
    await_ready!(coordinator, key_a)
    :ok = :sys.suspend(adapter_a)

    try do
      close = :gen_server.send_request(coordinator, {:close_adapter, key_a, :process_tree})
      waiting = :gen_server.send_request(coordinator, {:adapter_for, key_a})
      checkout = :gen_server.send_request(coordinator, {:adapter_for, key_b})
      assert {:reply, {:ok, adapter_b, 1}} = :gen_server.receive_response(checkout, 2_000)
      assert adapter_b != adapter_a
      assert :timeout = :gen_server.wait_response(waiting, 0)
      assert :timeout = :gen_server.wait_response(close, 0)
      :ok = :sys.resume(adapter_a)
      assert {:reply, :ok} = :gen_server.receive_response(close, 2_000)
      assert {:reply, {:ok, _successor, 2}} = :gen_server.receive_response(waiting, 2_000)
    after
      if Process.alive?(adapter_a), do: :sys.resume(adapter_a)
    end
  end

  test "checkouts queued during a close share exactly one successor", ctx do
    coordinator = start_fake_coordinator(ctx, :queued_close_coordinator)
    key = {:claude, "shared", "testhost"}
    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    await_ready!(coordinator, key)
    :ok = :sys.suspend(adapter)
    monitor = Process.monitor(adapter)

    try do
      close = :gen_server.send_request(coordinator, {:close_adapter, key, :process_tree})
      first = :gen_server.send_request(coordinator, {:adapter_for, key, []})
      second = :gen_server.send_request(coordinator, {:adapter_for, key})

      assert %{deferred_close_operations: [_, _]} = :sys.get_state(coordinator)
      assert :timeout = :gen_server.wait_response(first, 0)
      assert :timeout = :gen_server.wait_response(second, 0)
      assert DynamicSupervisor.count_children(ctx.sup).active == 1

      :ok = :sys.resume(adapter)
      assert {:reply, :ok} = :gen_server.receive_response(close, 2_000)
      assert_receive {:DOWN, ^monitor, :process, ^adapter, :normal}
      assert {:reply, {:ok, successor, 2}} = :gen_server.receive_response(first, 2_000)
      assert {:reply, {:ok, ^successor, 2}} = :gen_server.receive_response(second, 2_000)
      refute successor == adapter
      assert DynamicSupervisor.count_children(ctx.sup).active == 1
    after
      if Process.alive?(adapter), do: :sys.resume(adapter)
    end
  end

  test "shared Pi close starts each worker close and holds new worker checkout", ctx do
    coordinator = start_fake_coordinator(ctx, :shared_pi_close_coordinator, :pi)
    parent = {:pi, "shared", "testhost"}
    first = Harness.session_adapter_key(Harness.Pi, "first", "testhost")
    second = Harness.session_adapter_key(Harness.Pi, "second", "testhost")
    fresh = Harness.session_adapter_key(Harness.Pi, "fresh", "testhost")

    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, first)
    assert {:ok, other, 1} = AdapterCoordinator.adapter_for(coordinator, second)
    await_ready!(coordinator, first)
    await_ready!(coordinator, second)
    :ok = :sys.suspend(adapter)
    monitor = Process.monitor(other)

    try do
      close = :gen_server.send_request(coordinator, {:close_adapter, parent, :process_tree})
      assert_receive {:DOWN, ^monitor, :process, ^other, :normal}, 2_000
      checkout = :gen_server.send_request(coordinator, {:adapter_for, fresh})
      assert %{deferred_close_operations: [_]} = :sys.get_state(coordinator)
      assert :timeout = :gen_server.wait_response(checkout, 0)
      assert :timeout = :gen_server.wait_response(close, 0)

      :ok = :sys.resume(adapter)
      assert {:reply, :ok} = :gen_server.receive_response(close, 2_000)
      assert {:reply, {:ok, _new_worker, 1}} = :gen_server.receive_response(checkout, 2_000)
    after
      if Process.alive?(adapter), do: :sys.resume(adapter)
    end
  end

  test "a deferred shared Pi close waits for a newly admitted child's close", ctx do
    coordinator = start_fake_coordinator(ctx, :deferred_pi_close_coordinator, :pi)
    parent = {:pi, "shared", "testhost"}
    first = Harness.session_adapter_key(Harness.Pi, "first", "testhost")
    fresh = Harness.session_adapter_key(Harness.Pi, "fresh", "testhost")
    fresh_name = AdapterCoordinator.key_name(fresh)

    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, first)
    await_ready!(coordinator, first)
    :ok = :sys.suspend(adapter)

    {initial_close, checkout, child_close, shared_close} =
      try do
        initial_close =
          :gen_server.send_request(coordinator, {:close_adapter, parent, :process_tree})

        checkout = :gen_server.send_request(coordinator, {:adapter_for, fresh})

        child_close =
          :gen_server.send_request(coordinator, {:close_adapter, fresh, :process_tree})

        shared_close =
          :gen_server.send_request(coordinator, {:close_adapter, parent, :process_tree})

        assert %{deferred_close_operations: [_, _, _]} = :sys.get_state(coordinator)
        {initial_close, checkout, child_close, shared_close}
      after
        :ok = :sys.resume(adapter)
      end

    assert {:reply, :ok} = :gen_server.receive_response(initial_close, 2_000)

    assert {:reply, {:error, {:parked, ^fresh_name}}} =
             :gen_server.receive_response(checkout, 2_000)

    assert {:reply, :ok} = :gen_server.receive_response(child_close, 2_000)
    assert {:reply, :ok} = :gen_server.receive_response(shared_close, 2_000)

    subsequent = :gen_server.send_request(coordinator, {:adapter_for, fresh})
    assert {:reply, {:ok, _adapter, 3}} = :gen_server.receive_response(subsequent, 2_000)
    assert DynamicSupervisor.count_children(ctx.sup).active == 1
  end

  test "a stale close completion cannot settle a different generation", ctx do
    coordinator = start_fake_coordinator(ctx, :stale_close_coordinator)
    key = {:claude, "shared", "testhost"}
    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    await_ready!(coordinator, key)
    :ok = :sys.suspend(adapter)

    try do
      close = :gen_server.send_request(coordinator, {:close_adapter, key, :process_tree})
      assert %{task: task, generation: 1} = :sys.get_state(coordinator).closing[key]

      send(coordinator, {task.ref, {key, 0, :ok}})
      assert %{task: ^task, generation: 1} = :sys.get_state(coordinator).closing[key]
      assert HarnessProcess.parked?(ctx.db, key)
      assert :timeout = :gen_server.wait_response(close, 0)

      :ok = :sys.resume(adapter)
      assert {:reply, :ok} = :gen_server.receive_response(close, 2_000)
      assert {:ok, successor, 2} = AdapterCoordinator.adapter_for(coordinator, key)
      await_ready!(coordinator, key)
      entry = :sys.get_state(coordinator).adapters[key]

      send(coordinator, {task.ref, {key, 1, :ok}})
      assert ^entry = :sys.get_state(coordinator).adapters[key]
      assert Process.alive?(successor)
      refute HarnessProcess.parked?(ctx.db, key)
    after
      if Process.alive?(adapter), do: :sys.resume(adapter)
    end
  end

  test "planned close tears down the adapter without crash restart bookkeeping", ctx do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [
             harness: :claude,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir
           ]
         end,
         db: ctx.db,
         name: :planned_close_coordinator}
      )

    key = {:claude, "default", "testhost"}
    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)

    assert wait_until(fn -> AdapterCoordinator.ready?(coordinator, key) end, 500)

    ref = Process.monitor(adapter)

    assert :ok = AdapterCoordinator.close_adapter(coordinator, key)
    assert_receive {:DOWN, ^ref, :process, ^adapter, _reason}, 2_000

    # A planned teardown IS a death for generation purposes: the successor must
    # be a NEW generation, so nothing downstream can mistake it for the process
    # it replaced. Still no crash bookkeeping: no lifecycle row, no failure
    # count.
    assert coordinator_generation(coordinator, key) == 2
    assert EventLog.lifecycle_events(ctx.db) == []

    # The successor boots as generation 2.
    assert {:ok, _successor, 2} = AdapterCoordinator.adapter_for(coordinator, key)

    assert wait_until(fn -> AdapterCoordinator.ready?(coordinator, key) end, 500)
    assert coordinator_generation(coordinator, key) == 2
  end

  test "closing one Pi session worker reaps only its process group and leaves its sibling ready",
       ctx do
    script = Path.join(ctx.test_dir, "pi_session_worker.js")

    File.write!(script, """
    const fs = require("node:fs");
    const { spawn } = require("node:child_process");
    const rl = require("node:readline").createInterface({ input: process.stdin });
    const child = spawn("/bin/sh", ["-c", "exec sleep 300"], { stdio: "ignore" });
    fs.writeFileSync(process.env.PI_CHILD_PID_FILE, String(child.pid));
    const send = (o) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...o }) + "\\n");
    rl.on("line", (line) => {
      const m = JSON.parse(line);
      if (m.method === "initialize") send({ id: m.id, result: { protocolVersion: 1 } });
    });
    """)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn key, _ ->
           {:session, session_key} = Harness.adapter_key_scope(key)
           child_pid_file = Path.join(ctx.test_dir, session_key <> ".child-pid")

           [
             harness: :pi,
             cmd: [System.find_executable("node"), script],
             env: [{"PI_CHILD_PID_FILE", child_pid_file}],
             home: ctx.test_dir,
             cwd: ctx.test_dir,
             stderr_path: Path.join(ctx.test_dir, session_key <> ".stderr"),
             process_identity_dir: ctx.test_dir,
             process_helper: @process_helper
           ]
         end,
         db: ctx.db,
         name: :pi_session_process_group_coordinator}
      )

    key_a = Harness.session_adapter_key(Harness.Pi, "session-a", "testhost")
    key_b = Harness.session_adapter_key(Harness.Pi, "session-b", "testhost")

    assert {:ok, adapter_a, 1} = AdapterCoordinator.adapter_for(coordinator, key_a)
    assert {:ok, adapter_b, 1} = AdapterCoordinator.adapter_for(coordinator, key_b)
    await_ready!(coordinator, key_a)
    await_ready!(coordinator, key_b)

    pid_a = read_child_pid!(Path.join(ctx.test_dir, "session-a.child-pid"))
    pid_b = read_child_pid!(Path.join(ctx.test_dir, "session-b.child-pid"))
    rows = HarnessProcess.list(ctx.db)
    row_a = Enum.find(rows, &(&1.adapter_key == AdapterCoordinator.key_name(key_a)))
    row_b = Enum.find(rows, &(&1.adapter_key == AdapterCoordinator.key_name(key_b)))
    assert row_a.process_group_id != row_b.process_group_id
    ref = Process.monitor(adapter_a)

    assert :ok = AdapterCoordinator.close_adapter(coordinator, key_a)
    assert_receive {:DOWN, ^ref, :process, ^adapter_a, _reason}, 2_000
    assert eventually(fn -> not process_active?(pid_a) end)
    assert process_active?(pid_b)
    assert Process.alive?(adapter_b)
    assert AdapterCoordinator.ready?(coordinator, key_b)
    assert {:ok, ^adapter_b, 1} = AdapterCoordinator.adapter_for(coordinator, key_b)

    rows = Map.new(HarnessProcess.list(ctx.db), &{&1.adapter_key, &1})
    assert Map.fetch!(rows, AdapterCoordinator.key_name(key_a)).resolved_at
    assert Map.fetch!(rows, AdapterCoordinator.key_name(key_b)).resolved_at == nil
  end

  test "load-slot queue caps concurrency at three and releases on borrower exit", ctx do
    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ -> [] end,
         db: ctx.db,
         name: :"coordinator_#{System.unique_integer([:positive])}"}
      )

    parent = self()

    tasks =
      for i <- 1..6 do
        Task.async(fn ->
          send(parent, {:asking, i})

          AdapterCoordinator.with_load_slot(coordinator, "testhost", fn ->
            send(parent, {:entered, i, self()})
            receive do: (:release -> :ok)
          end)
        end)
      end

    # Every borrower HOLDS its slot until released, so "three at once" is observed
    # rather than inferred. The old shape gave each borrower a 40ms sleep and read
    # a high-water mark afterwards: under load a borrower could enter and leave
    # before a sibling was scheduled, and a correct cap read as 2.
    for _ <- 1..6, do: assert_receive({:asking, _})

    # The COORDINATOR's own books are the barrier, because only it can evidence
    # that a borrower asked. Mailbox order is a guarantee about ONE sender pair,
    # and these are six senders: a `:sys.get_state` from the test process can be
    # answered before a borrower's acquire arrives, leaving the refute below free
    # to pass because the stragglers had not asked yet rather than because the cap
    # held.
    #
    # It is the SPLIT that has to be asserted, not the total. Six borrowers accounted
    # for is satisfied by an uncapped coordinator reporting six ACTIVE, and then the
    # refute passes whenever only three of them happen to resume inside its 50ms.
    # {3, 3} is a shape only a coordinator that actually held the cap can produce, so
    # the fail-before stops depending on how the scheduler feels.
    assert wait_until(fn -> load_slot_split(coordinator, "testhost") == {3, 3} end)

    holders = for _ <- 1..3, do: assert_receive({:entered, _i, _pid})
    refute_receive {:entered, _, _}, 50

    release = fn entered -> for {:entered, _i, pid} <- entered, do: send(pid, :release) end
    release.(holders)

    # The queue drains onto the freed slots rather than staying wedged.
    release.(for _ <- 1..3, do: assert_receive({:entered, _i, _pid}))
    Enum.each(tasks, &Task.await(&1, 5_000))
  end

  test "load slots for different machines run concurrently", ctx do
    old_value = Application.get_env(:tightbeam, :adapter_load_soft_cap)

    on_exit(fn ->
      if old_value,
        do: Application.put_env(:tightbeam, :adapter_load_soft_cap, old_value),
        else: Application.delete_env(:tightbeam, :adapter_load_soft_cap)
    end)

    Application.put_env(:tightbeam, :adapter_load_soft_cap, 1)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ -> [] end,
         db: ctx.db,
         name: :per_machine_load_cap}
      )

    parent = self()

    first =
      Task.async(fn ->
        AdapterCoordinator.with_load_slot(coordinator, "machine-a", fn ->
          send(parent, {:entered, "machine-a"})
          receive do: (:release -> :ok)
        end)
      end)

    assert_receive {:entered, "machine-a"}

    second =
      Task.async(fn ->
        AdapterCoordinator.with_load_slot(coordinator, "machine-b", fn ->
          send(parent, {:entered, "machine-b"})
        end)
      end)

    assert_receive {:entered, "machine-b"}, 500
    send(first.pid, :release)
    Task.await(first)
    Task.await(second)
  end

  test "load soft cap uses application config", ctx do
    old_value = Application.get_env(:tightbeam, :adapter_load_soft_cap)

    on_exit(fn ->
      if old_value,
        do: Application.put_env(:tightbeam, :adapter_load_soft_cap, old_value),
        else: Application.delete_env(:tightbeam, :adapter_load_soft_cap)
    end)

    Application.put_env(:tightbeam, :adapter_load_soft_cap, 1)

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ -> [] end,
         db: ctx.db,
         name: :configured_load_cap}
      )

    parent = self()

    first =
      Task.async(fn ->
        AdapterCoordinator.with_load_slot(coordinator, "testhost", fn ->
          send(parent, :first_entered)
          receive do: (:release_first -> :ok)
        end)
      end)

    assert_receive :first_entered

    second =
      Task.async(fn ->
        send(parent, :second_asking)

        AdapterCoordinator.with_load_slot(coordinator, "testhost", fn ->
          send(parent, :second_entered)
        end)
      end)

    # The barrier the refute needs: nothing here proved the second task had even
    # been SCHEDULED, so a cap that wrongly admitted it still looked blocked for
    # the whole 50ms window. The marker alone does not fix that — it is the task
    # speaking about itself, and a `:sys.get_state` from THIS process cannot be
    # ordered against a call sent by that one. Nor does a count of two: an uncapped
    # coordinator reports two ACTIVE, and the refute then rides on the second task
    # staying descheduled. Only {1, 1} — one holding, one waiting its turn — says
    # the cap turned the second borrower away rather than admitting it.
    assert_receive :second_asking
    assert wait_until(fn -> load_slot_split(coordinator, "testhost") == {1, 1} end)
    refute_receive :second_entered, 50
    send(first.pid, :release_first)
    assert_receive :second_entered
    Task.await(first)
    Task.await(second)
  end

  ## Task #14 — the guard covers the ACTION, not the RECORD

  test "checkout before DOWN allocates one fresh successor generation", ctx do
    key = {:claude, "shared", "testhost"}

    coordinator =
      start_fake_coordinator(ctx, :"before_down_#{System.unique_integer([:positive])}")

    assert {:ok, predecessor, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    await_ready!(coordinator, key)
    old_entry = :sys.get_state(coordinator).adapters[key]

    :ok = :sys.suspend(coordinator)

    on_exit(fn ->
      if Process.alive?(coordinator), do: :sys.resume(coordinator)
    end)

    caller = Task.async(fn -> AdapterCoordinator.adapter_for(coordinator, key) end)

    assert eventually(fn ->
             {:messages, messages} = Process.info(coordinator, :messages)

             Enum.any?(messages, fn
               {:"$gen_call", _, {:adapter_for, ^key}} -> true
               _ -> false
             end)
           end)

    monitor = Process.monitor(predecessor)
    Process.exit(predecessor, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^predecessor, :killed}
    :ok = :sys.resume(coordinator)

    assert {:ok, successor, 2} = Task.await(caller, 5_000)
    refute successor == predecessor
    await_ready!(coordinator, key)
    state = :sys.get_state(coordinator)
    assert %{pid: ^successor, generation: 2, timer: nil, failures: 0} = state.adapters[key]
    refute Map.has_key?(state.monitors, old_entry.monitor)

    assert Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "adapter_down" and event.detail =~ "absorbed=true"
           end)

    owner = self()
    caller_owner = spawn(fn -> receive do: (:stop -> :ok) end)

    scope = %{
      lane_pid: owner,
      gateway_pid: caller_owner,
      callback: fn _, _, _ -> send(owner, :stale_probe_entered) end
    }

    on_exit(fn -> send(caller_owner, :stop) end)

    assert {:error, :generation_unavailable} =
             AdapterCoordinator.with_generation_fence(coordinator, key, 1, scope)

    refute_receive :stale_probe_entered
    scope = %{scope | callback: fn pid, generation, valid? -> {pid, generation, valid?.()} end}

    assert {:ok, {^successor, 2, true}} =
             AdapterCoordinator.with_generation_fence(coordinator, key, 2, scope)
  end

  test "a death absorbed by a replacement is recorded and told, but restarts nothing", ctx do
    key = {:claude, "shared", "testhost"}
    coordinator = start_fake_coordinator(ctx, :"absorbed_#{System.unique_integer([:positive])}")

    session_key = seed_session!(ctx.db)
    running_turn!(ctx.db, session_key)

    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    await_ready!(coordinator, key)

    # The race this guard exists for, made deterministic: a :DOWN arriving under
    # a monitor ref the entry has already replaced. Only the ref is synthetic —
    # the branch it selects is the production one.
    stale_ref = make_ref()

    # Ready, like the instance a real absorbed :DOWN belongs to: it had booted
    # and was serving before a replacement took the entry over.
    :sys.replace_state(coordinator, fn state ->
      %{
        state
        | monitors: Map.put(state.monitors, stale_ref, key),
          ready_refs: MapSet.put(state.ready_refs, stale_ref)
      }
    end)

    send(coordinator, {:DOWN, stale_ref, :process, adapter, :killed})
    _ = :sys.get_state(coordinator)

    assert [%{kind: "adapter_down", subject: "claude:shared@testhost", detail: detail}] =
             EventLog.lifecycle_events(ctx.db)

    assert detail =~ "absorbed=true"

    # The ACTION stayed gated: no generation bump, no restart timer, and the
    # live adapter the replacement owns was not nilled out.
    assert coordinator_generation(coordinator, key) == 1
    assert %{pid: ^adapter, timer: nil} = :sys.get_state(coordinator).adapters[key]

    # The resident session is still TOLD: the message claims only that the
    # engine stopped, which is true of an absorbed death too, so there is no
    # attribution to get wrong.
    assert [marker] = Tightbeam.Projection.list_after(ctx.db, session_key, nil, 10)
    assert marker.content =~ "[adapter down]"
  end

  test "readiness is credited to the instance the ready message names, not to the entry", ctx do
    key = {:claude, "shared", "testhost"}
    coordinator = start_fake_coordinator(ctx, :"credit_#{System.unique_integer([:positive])}")

    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    await_ready!(coordinator, key)

    # Wind readiness back so the credit is observable, then replay the ready
    # message under a FOREIGN pid — the shape of an instance that announced
    # readiness, died, and had a replacement installed before the coordinator
    # got to the message.
    :sys.replace_state(coordinator, fn state ->
      %{
        state
        | adapters: Map.update!(state.adapters, key, &%{&1 | ready: false}),
          ready_refs: MapSet.new()
      }
    end)

    send(coordinator, {:adapter_ready, key, self()})
    state = :sys.get_state(coordinator)
    refute state.adapters[key].ready, "a foreign instance's ready credited this entry"
    assert MapSet.size(state.ready_refs) == 0

    # The instance the entry DOES point at is credited, and its monitor ref is
    # what gets remembered — that ref is the identity a later :DOWN asks about.
    send(coordinator, {:adapter_ready, key, adapter})
    state = :sys.get_state(coordinator)
    assert state.adapters[key].ready
    assert MapSet.member?(state.ready_refs, state.adapters[key].monitor)
  end

  test "a ready adapter's death is told even when a replacement already took the entry over",
       ctx do
    key = {:claude, "shared", "testhost"}
    coordinator = start_fake_coordinator(ctx, :"absorbed2_#{System.unique_integer([:positive])}")

    session_key = seed_session!(ctx.db)

    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    await_ready!(coordinator, key)

    # The state an absorbed death actually presents, injected rather than raced
    # into being: the instance that DIED had booted (its ref is in ready_refs),
    # while the entry now describes the replacement that took over and has not
    # booted yet (ready: false). Driving it with a second live adapter cannot
    # pin this — its own {:adapter_ready, key} can overtake the :DOWN in the
    # mailbox, and the test then passes for the wrong reason.
    #
    # Readiness asked of the ENTRY answers for the successor and this genuine
    # post-ready death goes silent; asked of the REF it answers for the instance
    # that died. Nothing re-marks the entry ready here, so the distinction is
    # the only thing this test can be reading.
    stale_ref = make_ref()

    :sys.replace_state(coordinator, fn state ->
      %{
        state
        | monitors: Map.put(state.monitors, stale_ref, key),
          ready_refs: MapSet.put(state.ready_refs, stale_ref),
          adapters: Map.update!(state.adapters, key, &%{&1 | ready: false})
      }
    end)

    send(coordinator, {:DOWN, stale_ref, :process, adapter, :killed})
    _ = :sys.get_state(coordinator)

    assert [%{kind: "adapter_down"}] = EventLog.lifecycle_events(ctx.db)
    assert [marker] = Tightbeam.Projection.list_after(ctx.db, session_key, nil, 10)
    assert marker.content =~ "[adapter down]"
  end

  test "an adapter that never became ready messages nobody", ctx do
    key = {:claude, "shared", "testhost"}

    # `false` never speaks the ACP handshake, so this adapter dies during boot
    # and is never marked ready. A boot-failure cascade runs this five times
    # before the circuit opens; posting each one to every session on the host
    # is the firehose the audit exists to prevent.
    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         backoff_base_ms: 60_000,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn _, _ ->
           [harness: :claude, cmd: [System.find_executable("false")], home: "/tmp", cwd: "/tmp"]
         end,
         db: ctx.db,
         name: :"never_ready_#{System.unique_integer([:positive])}"}
      )

    session_key = seed_session!(ctx.db)
    _seq = running_turn!(ctx.db, session_key)

    assert {:ok, _pid, 1} = AdapterCoordinator.adapter_for(coordinator, key)

    assert eventually(fn -> EventLog.lifecycle_events(ctx.db) != [] end)

    # The death is still ON THE RECORD; only the interruption is withheld.
    assert [%{kind: "adapter_down"}] = EventLog.lifecycle_events(ctx.db)
    assert Tightbeam.Projection.list_after(ctx.db, session_key, nil, 10) == []
  end

  test "a death posts a fault message the session's reader sees", ctx do
    key = {:claude, "shared", "testhost"}
    coordinator = start_fake_coordinator(ctx, :"halted_#{System.unique_integer([:positive])}")

    session_key = seed_session!(ctx.db)

    seq = running_turn!(ctx.db, session_key)
    :ok = Tightbeam.Ledger.stamp_adapter(ctx.db, seq, 1)

    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    await_ready!(coordinator, key)
    Process.exit(adapter, :kill)

    assert eventually(fn -> coordinator_generation(coordinator, key) == 2 end)

    assert [%{kind: "adapter_down"}] = EventLog.lifecycle_events(ctx.db)

    # A message a clawline client renders and replays — the counterpart of the
    # "[adapter recovered]" probe that already reaches this reader.
    assert [marker] = Tightbeam.Projection.list_after(ctx.db, session_key, nil, 10)
    assert marker.content =~ "[adapter down]"
    assert marker.content =~ "claude:shared@testhost"
    assert marker.sender == "process:tightbeam"
    assert marker.attention_tier == 0

    assert Tightbeam.Wire.Payloads.server_message(marker)["attentionTier"] == 0
  end

  test "a session resident on the adapter is told even with no turn in flight", ctx do
    key = {:claude, "shared", "testhost"}
    coordinator = start_fake_coordinator(ctx, :"unstamped_#{System.unique_integer([:positive])}")

    # No turn at all. The engine this session runs on died and its harness
    # context went with it, which is true whether or not a prompt was in
    # flight — and the turn-attribution predicates that would have excluded
    # this session are exactly what three review rounds found unsound.
    session_key = seed_session!(ctx.db)

    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    await_ready!(coordinator, key)
    Process.exit(adapter, :kill)

    assert eventually(fn -> coordinator_generation(coordinator, key) == 2 end)

    assert [%{kind: "adapter_down"}] = EventLog.lifecycle_events(ctx.db)
    assert [marker] = Tightbeam.Projection.list_after(ctx.db, session_key, nil, 10)
    assert marker.content =~ "[adapter down]"
  end

  test "a death on a key no session is resident to messages nobody", ctx do
    # The session below lives on `testhost`; this adapter serves `otherhost`.
    key = {:claude, "shared", "otherhost"}
    coordinator = start_fake_coordinator(ctx, :"idle_#{System.unique_integer([:positive])}")

    session_key = seed_session!(ctx.db)

    assert {:ok, adapter, 1} = AdapterCoordinator.adapter_for(coordinator, key)
    await_ready!(coordinator, key)
    Process.exit(adapter, :kill)

    assert eventually(fn -> coordinator_generation(coordinator, key) == 2 end)

    # The record is unconditional; the interruption is not.
    assert [%{kind: "adapter_down"}] = EventLog.lifecycle_events(ctx.db)
    assert Tightbeam.Projection.list_after(ctx.db, session_key, nil, 10) == []
  end

  test "a Pi placement readiness death does not notify or stop session workers", ctx do
    session_row_key =
      seed_session!(ctx.db,
        harness: "pi",
        provider: "opencode_go",
        model: Tightbeam.Model.new("opencode-go/gpt-5.6-luna")
      )

    coordinator =
      start_fake_coordinator(ctx, :pi_readiness_only_coordinator, :pi)

    placement_key = {:pi, "shared", "testhost"}
    worker_key = Harness.session_adapter_key(Harness.Pi, session_row_key, "testhost")

    assert {:ok, readiness_adapter, 1} =
             AdapterCoordinator.adapter_for(coordinator, placement_key)

    assert {:ok, session_adapter, 1} = AdapterCoordinator.adapter_for(coordinator, worker_key)
    await_ready!(coordinator, placement_key)
    await_ready!(coordinator, worker_key)

    Process.exit(readiness_adapter, :kill)

    assert eventually(fn -> coordinator_generation(coordinator, placement_key) == 2 end)
    assert Process.alive?(session_adapter)
    assert AdapterCoordinator.ready?(coordinator, worker_key)
    assert [] = Tightbeam.Projection.list_after(ctx.db, session_row_key, nil, 10)
  end

  test "a Pi placement launch does not fence workers, but an explicit park does", ctx do
    path = Path.join(ctx.test_dir, "pi-session-readiness.js")
    File.write!(path, @fake)

    placement_key = {:pi, "shared", "testhost"}
    worker_key = Harness.session_adapter_key(Harness.Pi, "session-a", "testhost")
    blocked_worker_key = Harness.session_adapter_key(Harness.Pi, "session-b", "testhost")

    coordinator =
      start_supervised!(
        {AdapterCoordinator,
         adapter_sup: ctx.sup,
         adapter_context: fn _ -> [] end,
         adapter_opts: fn key, _ ->
           process_key =
             key
             |> AdapterCoordinator.key_name()
             |> String.replace(~r/[^a-zA-Z0-9._-]/, "_")

           [
             harness: :pi,
             cmd: [System.find_executable("node"), path],
             home: ctx.test_dir,
             cwd: ctx.test_dir,
             stderr_path: Path.join(ctx.test_dir, process_key <> ".stderr"),
             process_identity_dir: Path.join(ctx.test_dir, "process-identities"),
             process_helper: @process_helper
           ]
         end,
         db: ctx.db,
         name: :pi_readiness_launch_does_not_fence_workers}
      )

    assert {:ok, _readiness_adapter, 1} =
             AdapterCoordinator.adapter_for(coordinator, placement_key)

    await_ready!(coordinator, placement_key)

    placement_name = AdapterCoordinator.key_name(placement_key)

    assert [%{adapter_key: ^placement_name, state: "running", resolved_at: nil}] =
             HarnessProcess.list(ctx.db)

    assert HarnessProcess.fenced?(ctx.db, placement_key)
    refute HarnessProcess.parked?(ctx.db, placement_key)

    assert {:ok, _session_adapter, 1} = AdapterCoordinator.adapter_for(coordinator, worker_key)
    await_ready!(coordinator, worker_key)

    assert {:ok, :park_recorded} =
             DB.transaction(ctx.db, fn txn ->
               _ = HarnessProcess.begin_park_in_txn(txn, placement_key)
               :park_recorded
             end)

    assert HarnessProcess.parked?(ctx.db, placement_key)

    assert {:error, {:park_fenced, ^placement_name}} =
             AdapterCoordinator.adapter_for(coordinator, blocked_worker_key)
  end

  # `start_supervised!` is not a boot barrier: Acp.Adapter returns from init
  # before `node` is spawned, and only {:adapter_ready, key} marks the entry
  # ready. A death BEFORE that point is a boot failure, which deliberately
  # messages nobody — so a test about a working engine dying must wait here.
  defp await_ready!(coordinator, key) do
    assert wait_until(
             fn -> AdapterCoordinator.ready?(coordinator, key) end,
             2_000
           )
  end

  defp seed_session!(db, opts \\ []) do
    :ok = DB.execute(db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla',0,1)")
    session_key = "agent:main:clawline:carla:main"

    Tightbeam.Org.create(db, %{
      session_key: session_key,
      display_name: "Main",
      kind: "main",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: Keyword.get(opts, :harness, "claude"),
      provider: Keyword.get(opts, :provider, "anthropic"),
      model: Keyword.get(opts, :model, Tightbeam.Model.new("claude-fable-5"))
    })

    session_key
  end

  defp running_turn!(db, session_key) do
    {:ok, seq} =
      Tightbeam.Ledger.enqueue(db, %{
        session_key: session_key,
        message_id: "m_#{System.unique_integer([:positive])}",
        origin: "user:carla",
        prompt: "do the thing"
      })

    {:ok, _turn} = Tightbeam.Ledger.claim_next(db, session_key, "lane")
    seq
  end

  defp start_fake_coordinator(ctx, name, harness \\ :claude) do
    path = Path.join(ctx.test_dir, "fake_harness.js")
    File.write!(path, @fake)

    start_supervised!(
      {AdapterCoordinator,
       adapter_sup: ctx.sup,
       adapter_context: fn _ -> [] end,
       adapter_opts: fn _, _ ->
         [
           harness: harness,
           cmd: [System.find_executable("node"), path],
           home: ctx.test_dir,
           cwd: ctx.test_dir
         ]
       end,
       db: ctx.db,
       name: name}
    )
  end

  defp eventually(fun, tries \\ 40) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(10)
        eventually(fun, tries - 1)
    end
  end

  # Check-side wait bounded by a monotonic deadline rather than an attempt
  # count, so slow predicate calls under load cannot shrink the window.
  defp eventually_within(fun, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    eventually_until(fun, deadline)
  end

  defp eventually_until(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(10)
        eventually_until(fun, deadline)
    end
  end

  defp read_child_pid!(path) do
    assert wait_until(fn -> File.exists?(path) end, 1_000)
    {pid, ""} = path |> File.read!() |> String.trim() |> Integer.parse()
    pid
  end

  defp process_active?(pid) do
    case System.cmd("ps", ["-o", "stat=", "-p", Integer.to_string(pid)], stderr_to_stdout: true) do
      {state, 0} -> not String.starts_with?(String.trim(state), "Z")
      _ -> false
    end
  end
end
