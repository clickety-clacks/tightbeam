[payload, base] = System.argv()
payload = Path.expand(payload)
^payload = Application.app_dir(:tightbeam) |> Path.expand()
false = File.exists?(base)

{:ok, _} = Application.ensure_all_started(:exqlite)
{:ok, _} = Application.ensure_all_started(:crypto)
Application.put_env(:tightbeam, :autostart, false)
Application.put_env(:tightbeam, :base_dir, base)
# Every wait below is for work that, if the held publication blocked it, would
# never finish before the publication is released at the end. A budget only
# bounds how long that failure takes to report, so it is sized for a loaded
# two-scheduler CI runner, where one boot alone has taken several seconds.
progress_ms = 10_000
Application.put_env(:ex_unit, :assert_receive_timeout, progress_ms)

alias Tightbeam.{Boot, DB, Ledger, Model, ModelCatalog, NoticeBatcher, Org, SessionLane, Wakes}
import ExUnit.Assertions

{:ok, db} =
  DB.start_link(path: Path.join(base, "state.db"), name: DB, guard_inputs: [])

:ignore = Boot.start_link(%{base_dir: base})

for session_key <- ["lane-rootfix", "wake-rootfix"] do
  Org.create(db, %{
    session_key: session_key,
    display_name: session_key,
    owner_user_id: "rootfix-owner",
    origin: "user:rootfix-owner",
    archetype: "default",
    host: Tightbeam.Placement.local_host_name(),
    harness: "claude",
    provider: "anthropic",
    model: Model.new("fable")
  })
end

{:ok, task_sup} = Task.Supervisor.start_link([])
{:ok, _registry} = Registry.start_link(keys: :unique, name: Tightbeam.LaneRegistry)

{:ok, catalog} =
  ModelCatalog.start_link(
    base_dir: base,
    db: db,
    credential_status: fn _provider, _host -> {:needs_onboarding, :rootfix_fixture} end,
    name: :rootfix_model_catalog
  )

# Complete one ordinary read first. The trigger below must exercise the
# catalog's real Placement.hosts/2 database read, not a hosts test double.
catalog_before = GenServer.call(catalog, :get, progress_ms)
true = is_map(catalog_before)

parent = self()
{:ok, conn_registry} = Tightbeam.ConnRegistry.start_link(name: :rootfix_conn_registry)

{:ok, delivery_lane} =
  Tightbeam.NoticeBatcherFixture.LaneStub.start_link(:rootfix_delivery_lane)

{:ok, scheduler} =
  Wakes.start_link(
    db: db,
    name: :rootfix_wake_scheduler,
    tick_ms: 60_000,
    delivery_opts: [conn_registry: conn_registry, lane_manager: delivery_lane],
    deliver: fn _wake -> flunk("normal wake must commit its actual recipient turn") end
  )

wake =
  Wakes.schedule(db, %{
    session_key: "wake-rootfix",
    origin: "user:rootfix-owner",
    owner_user_id: "rootfix-owner",
    prompt: "wake through the stalled owner",
    due_at: System.system_time(:millisecond)
  })

runner = fn turn ->
  send(parent, {:runner_started, turn.seq, self()})

  receive do
    :release_runner -> {:ok, %{text: "lane complete"}}
  end
end

{:ok, lane} =
  SessionLane.start_link(
    session_key: "lane-rootfix",
    db: db,
    task_sup: task_sup,
    runner: runner,
    on_terminal: fn session_key, seq -> send(parent, {:lane_terminal, session_key, seq}) end
  )

{:ok, lane_seq} =
  Ledger.enqueue(db, %{
    session_key: "lane-rootfix",
    message_id: "m_rootfix_lane",
    origin: "user:rootfix-owner",
    prompt: "finalize through the stalled owner"
  })

# The initial nudge can run before enqueue; the explicit nudge plus this barrier
# makes the runner's execution the fact that opens the trigger window.
:ok = SessionLane.nudge("lane-rootfix")

{_, runner_pid} =
  receive do
    {:runner_started, ^lane_seq, pid} -> {lane_seq, pid}
  after
    progress_ms -> raise "lane runner did not start"
  end

wake_id = wake.wake_id

publication =
  Task.async(fn ->
    DB.transaction_then(
      db,
      fn _txn -> :prepared end,
      fn :prepared ->
        send(parent, {:publication_started, self()})

        receive do
          :release_publication -> :published
        end
      end
    )
  end)

publication_pid =
  receive do
    {:publication_started, pid} -> pid
  after
    progress_ms -> raise "publication callback did not start"
  end

# Wakes.fire_due/1 and ModelCatalog.get/1 call with GenServer's 5 s default,
# shorter than these waits, and ModelCatalog.get/1 turns its own timeout into
# an empty catalog; so the fixture makes the same calls with its own budget.
wake_task = Task.async(fn -> GenServer.call(scheduler, :fire_due, progress_ms) end)
catalog_task = Task.async(fn -> GenServer.call(catalog, :get, progress_ms) end)
send(runner_pid, :release_runner)

# Finalization owns its own control scenario. Waiting for the lane's terminal
# receipt before boot prevents Boot.recover_running/1 from racing this fixture's
# deliberately running turn and changing the expected delivery outcome.
assert_receive {:lane_terminal, "lane-rootfix", ^lane_seq}

wake_before_release = Task.yield(wake_task, progress_ms)
catalog_before_release = Task.yield(catalog_task, progress_ms)
boot_task = Task.async(fn -> Boot.start_link(%{base_dir: base}) end)
boot_before_release = Task.await(boot_task, 3 * progress_ms)

assert {:ok, :ok} = wake_before_release
assert {:ok, inventories} = catalog_before_release
assert is_map(inventories)
assert :ignore = boot_before_release

assert [%{delivery_wake_id: carrier_wake_id, member_state: "included", batch_state: "delivered"}] =
         NoticeBatcher.source_refs(db, wake_id)

assert carrier_wake_id != wake_id
assert Wakes.get(db, wake_id).state == "fired"
assert Wakes.get(db, wake_id).prompt == wake.prompt
assert Wakes.get(db, carrier_wake_id).state == "fired"

assert {:ok, [["wake-rootfix", "queued", content]]} =
         DB.query(
           db,
           "SELECT t.sessionKey,t.status,m.content FROM turns t JOIN messages m ON m.id=t.messageId WHERE t.wakeId=?1",
           [carrier_wake_id]
         )

assert content =~ wake.prompt
assert content =~ wake_id

assert {:ok, [[1]]} =
         DB.query(db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [carrier_wake_id])

assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [wake_id])
assert {:ok, before_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
assert {:ok, before_messages} = DB.query(db, "SELECT * FROM messages ORDER BY seq")
assert :ok = GenServer.call(scheduler, :fire_due, progress_ms)
assert {:ok, ^before_turns} = DB.query(db, "SELECT * FROM turns ORDER BY seq")
assert {:ok, ^before_messages} = DB.query(db, "SELECT * FROM messages ORDER BY seq")

send(publication_pid, :release_publication)
assert {:ok, :published} = Task.await(publication)

assert Wakes.get(db, wake.wake_id).state == "fired"
assert Wakes.get(db, carrier_wake_id).state == "fired"
assert {:ok, [["delivered"]]} = DB.query(db, "SELECT status FROM turns WHERE seq=?1", [lane_seq])
assert Process.alive?(catalog)
assert Process.alive?(scheduler)
assert Process.alive?(lane)
assert :ok = GenServer.stop(lane)
assert :ok = GenServer.stop(catalog)
assert :ok = GenServer.stop(scheduler)
assert :ok = GenServer.stop(delivery_lane)
assert :ok = GenServer.stop(conn_registry)
assert :ok = GenServer.stop(task_sup)
assert :ok = GenServer.stop(db)

IO.puts("db-timeout-rootfix-integration: ok")
