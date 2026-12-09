alias Tightbeam.{Boot, DB, Harness}

[payload, base | options] = System.argv()
recovery_probe? = options == ["record-recovery"]
owner_restart? = options == ["database-owner-restart"]
lost_signal? = options == ["recognition-lost-signal"]
database_refusal? = options == ["database-admission-refusal"]
catalog_refusal? = options == ["catalog-publication-refusal"]
readiness_overload? = options == ["adapter-readiness-overload"]

epoch_refusal =
  case options do
    ["shared-store-refusal"] ->
      {"SELECT RAISE(ABORT, 'fixture shared epoch write unavailable')",
       "fixture shared epoch write unavailable"}

    ["sqlite-prepare-refusal"] ->
      {"INSERT INTO fixture_missing_epoch_table VALUES (1)", "fixture_missing_epoch_table"}

    _ ->
      nil
  end

true =
  options == [] or recovery_probe? or owner_restart? or lost_signal? or database_refusal? or
    catalog_refusal? or readiness_overload? or epoch_refusal != nil

true = Path.expand(payload) == Path.expand(Application.app_dir(:tightbeam))
arena = Path.expand(base)
^arena = System.fetch_env!("TIGHTBEAM_BASE_DIR") |> Path.expand()
"test" = System.fetch_env!("MIX_ENV")

{:ok, _} = Application.ensure_all_started(:exqlite)
{:ok, _} = Application.ensure_all_started(:crypto)
System.put_env("RECOVERY_FIXTURE_ARENA", arena)
Application.put_env(:tightbeam, :autostart, false)
Application.put_env(:tightbeam, :base_dir, base)
Application.put_env(:tightbeam, :fixture_harness, true)
Application.put_env(:tightbeam, :local_host_name, "testhost")
Application.put_env(:tightbeam, :kungfu_bundle_root_dir, Path.expand("fixtures/kungfu", __DIR__))

false = File.exists?(base)
{:ok, db} = DB.start_link(path: Path.join(base, "state.db"), name: DB, guard_inputs: [])
:ignore = Boot.start_link(%{base_dir: base})
recovery = if recovery_probe?, do: Tightbeam.GatewayRecoveryFixture.seed!(db)

epochs_before =
  if epoch_refusal do
    # Every boot must commit a shared epoch before it can run business recovery.
    # This disposable trigger refuses only that shared write.
    {trigger_statement, _cause} = epoch_refusal

    :ok =
      DB.execute(db, """
      CREATE TRIGGER fixture_unavailable_epoch BEFORE INSERT ON boot_epochs
      BEGIN #{trigger_statement}; END
      """)

    {:ok, epochs} = DB.query(db, "SELECT epoch, cleanShutdownAt FROM boot_epochs ORDER BY epoch")
    epochs
  end

:ok = GenServer.stop(db)
{:ok, candidate_law} = Tightbeam.Identity.learn!(base, "agentic-engineering", "test")
{:ok, _revision} = Tightbeam.Identity.publish_live!(base, candidate_law)

if owner_restart? do
  rules = Path.join(base, "identity/rules")
  File.mkdir_p!(rules)

  File.write!(Path.join(rules, "restart-filing.toml"), """
  [[rule]]
  archetypes = ["*"]
  name = "restart-filing"
  verb = "condition"
  edges = ["row-commit"]
  effect = "remedy"
  text = "notify the recipient when the request is filed"
  deny_when = [{ fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" }]

  [rule.remedy]
  action = "wake"
  target_session = "agent:overload:recipient"
  [rule.remedy.params]
  prompt = "Review {decision_request_id}"
  """)
end

File.write!(Path.join(base, ".soak-arena"), "tightbeam recovery acceptance arena v1\n")
Tightbeam.RecoveryFixture.place_adapter!(base, seed_credential: false)

tripwire = Path.join(base, "forbidden-execution.log")
bin = Path.join(base, "fixture-bin")
File.mkdir_p!(bin)

for name <- ["claude", "codex", "fixture"] do
  path = Path.join(bin, name)

  File.write!(path, """
  #!/bin/sh
  if [ '#{name}' = codex ] && [ "$#" = 2 ] && [ "$1" = --dangerously-bypass-hook-trust ] && [ "$2" = --version ]; then
    shift
  fi
  if [ "$#" = 1 ] && [ "$1" = --version ]; then
    echo '#{name} fixture-only 0.0.0'
    exit 0
  fi
  echo '#{name}: forbidden non-probe' >> "$GUARD_TRIPWIRE"
  exit 64
  """)

  File.chmod!(path, 0o755)
end

for name <- ["npm", "ssh"] do
  path = Path.join(bin, name)
  File.write!(path, "#!/bin/sh\necho '#{name}: forbidden' >> \"$GUARD_TRIPWIRE\"\nexit 64\n")
  File.chmod!(path, 0o755)
end

System.put_env("GUARD_TRIPWIRE", tripwire)
System.put_env("PATH", bin <> ":" <> System.fetch_env!("PATH"))
for module <- Harness.all(), key <- module.credential_env_vars(), do: System.delete_env(key)

Application.put_env(:tightbeam, :drain_timeout_ms, 1_000)
Application.put_env(:tightbeam, :base_dir, arena)
Application.put_env(:tightbeam, :cwd, Path.join(arena, "work"))
Application.put_env(:tightbeam, :port, 0)
Application.put_env(:tightbeam, :default_harness, :fixture)
Application.put_env(:tightbeam, :default_model, Tightbeam.Model.new("fixture-model"))
Application.put_env(:tightbeam, :autostart, true)
File.mkdir_p!(Path.join(arena, "work"))
arena_tmp = Path.join(arena, "tmp")
File.mkdir_p!(arena_tmp)
System.put_env("TMPDIR", arena_tmp)

if database_refusal? do
  Application.put_env(:tightbeam, :live_base_guard, unexpected: true)
  Process.flag(:trap_exit, true)

  {:error, {:shutdown, {:failed_to_start_child, DB, {%ArgumentError{message: cause}, _stack}}}} =
    Tightbeam.Application.start(:normal, [])

  "guard inputs accept only an exact transition" = cause
  nil = Process.whereis(Tightbeam.RuntimeSupervisor)
  false = File.exists?(Path.join(base, "gateway.json"))
  IO.puts("gateway recovery: supervisor reported database admission refusal")
  System.halt(0)
end

if catalog_refusal? do
  absent = Path.join(base, "missing-catalog-directory")

  try do
    Tightbeam.StartupPhase.run(:publish_harness_catalog, fn ->
      Boot.write_harnesses!(absent, "[]")
    end)

    raise "expected catalog write refusal"
  rescue
    error in File.Error ->
      true = error.action =~ "write"
      true = String.starts_with?(error.path, Path.join(absent, "harnesses.json"))
  end

  catalog = Path.join(base, "harnesses.json")
  File.rm!(catalog)
  File.mkdir!(catalog)
  Process.flag(:trap_exit, true)

  {:error,
   {:shutdown, {:failed_to_start_child, Boot, {:EXIT, {%File.RenameError{} = refusal, _stack}}}}} =
    Tightbeam.Application.start(:normal, [])

  ^catalog = refusal.destination
  nil = Process.whereis(Tightbeam.RuntimeSupervisor)
  false = File.exists?(Path.join(base, "gateway.json"))
  IO.puts("gateway recovery: supervisor reported catalog rename refusal")
  System.halt(0)
end

if epoch_refusal do
  Process.flag(:trap_exit, true)

  {:error, {:shutdown, {:failed_to_start_child, Boot, failure}}} =
    Tightbeam.Application.start(:normal, [])

  {_statement, cause} = epoch_refusal
  true = inspect(failure) =~ cause

  for name <- [Tightbeam.RuntimeSupervisor, Tightbeam.LaneManager, DB],
      do: nil = Process.whereis(name)

  false = File.exists?(Path.join(base, "gateway.json"))
  {:ok, verify} = DB.start_link(path: Path.join(base, "state.db"), name: DB, guard_inputs: [])

  {:ok, ^epochs_before} =
    DB.query(verify, "SELECT epoch, cleanShutdownAt FROM boot_epochs ORDER BY epoch")

  :ok = GenServer.stop(verify)
  IO.puts("gateway recovery: supervisor reported shared epoch refusal before runtime admission")
  System.halt(0)
end

{:ok, _apps} = Application.ensure_all_started(:tightbeam)

%{user_id: "recovery-admin", is_admin: true} =
  Tightbeam.Devices.add_user(Tightbeam.DB, "recovery-admin", false)

config = %{
  base_dir: arena,
  cwd: Path.join(arena, "work"),
  port: 0,
  db: Tightbeam.DB,
  default_harness: :fixture,
  default_model: Tightbeam.Model.new("fixture-model"),
  max_live_sessions_per_user: Application.get_env(:tightbeam, :max_live_sessions_per_user),
  wake_tick_ms: 1_000,
  prod_limit: 3,
  escalation_decision_deadline_ms: 86_400_000,
  critical_lease_hard_cap_ms: 14_400_000,
  onboarding_lease_ms: 1_800_000
}

handlers = Tightbeam.Gateway.handlers(config)
onboard = handlers["onboard"]
call = %{origin: "user:recovery-admin", params: %{provider: "fixture-provider"}}

%{provider: :fixture_provider, status: "ready", staging_path: staging, lease_id: lease} =
  onboard.(put_in(call.params[:phase], "begin"))

File.write!(Path.join(Path.expand(staging), "fixture.json"), "fixture-provider-credential")

%{provider: :fixture_provider, status: "onboarded"} =
  onboard.(call |> put_in([:params, :phase], "finish") |> put_in([:params, :lease_id], lease))

:onboarded = Tightbeam.Credentials.status(:fixture_provider)
Tightbeam.Readiness.await_settled()

import ExUnit.Assertions
alias Tightbeam.{Model, Org, Wakes}

key = "agent:overload:recipient"

Org.create(DB, %{
  session_key: key,
  display_name: "Overload recipient",
  owner_user_id: "recovery-admin",
  origin: "user:recovery-admin",
  archetype: "agentic-engineering.coder",
  identity_name: "agentic-engineering.coder",
  identity_revision: Tightbeam.Identity.live_revision!(arena),
  host: "testhost",
  harness: "fixture",
  provider: "fixture_provider",
  model: Model.new("fixture-model")
})

# Settle startup recovery, including the Harklight listener manager, before measuring.
for name <- [
      Tightbeam.WakeScheduler,
      Tightbeam.LaneManager,
      Tightbeam.HarklightWakes
    ],
    do: :sys.get_state(name)

# The dedicated holder prod scheduler is idle until an operator opts in.
%{timer: nil} = :sys.get_state(Tightbeam.HolderProd.Scheduler)

runtime = Process.whereis(Tightbeam.RuntimeSupervisor)

children = fn ->
  Supervisor.which_children(runtime)
  |> Map.new(fn {id, pid, _, _} -> {id, pid} end)
end

before = children.()
root = Process.whereis(Tightbeam.Supervisor)

find_listener = fn children ->
  Enum.find_value(children, fn
    {{Bandit, _}, pid} -> pid
    {Bandit, pid} -> pid
    _ -> nil
  end)
end

listener = find_listener.(before)
assert is_pid(listener)
{:ok, {_address, port}} = ThousandIsland.listener_info(listener)

http_ok_at = fn port ->
  {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)

  :ok =
    :gen_tcp.send(socket, "GET /version HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")

  {:ok, response} = :gen_tcp.recv(socket, 0, 2_000)
  :gen_tcp.close(socket)
  assert response =~ "HTTP/1.1 200"
end

http_ok = fn -> http_ok_at.(port) end
http_ok.()

if lost_signal? do
  alias Tightbeam.{Recognition, RecognitionRestartProbe}

  probe_rows = fn ->
    {:ok, rows} = DB.query(DB, "SELECT id FROM recognition_restart_probe ORDER BY id")
    rows
  end

  pending = fn ->
    {:ok, rows} = DB.query(DB, "SELECT id FROM pending_recognition")
    rows
  end

  RecognitionRestartProbe.ensure_table!(DB)
  owner = Process.whereis(DB)
  worker = :sys.get_state(owner).retry
  # The serving owner's worker is active. It receives nothing from this
  # commit: it is suspended until the owner is killed, as if the writer
  # exited before sending the commit's handoff.
  assert %{ready: true} = :sys.get_state(worker)
  :ok = :sys.suspend(worker)
  due_at = System.system_time(:millisecond) + 300
  before = MapSet.new(pending.())

  {:ok, _} =
    DB.transaction(DB, fn txn ->
      Recognition.record(txn, &RecognitionRestartProbe.recognize/2, 1, [], next_at: due_at)
    end)

  assert [[row_id]] = pending.() |> MapSet.new() |> MapSet.difference(before) |> MapSet.to_list()

  assert {:ok, [[^due_at]]} =
           DB.query(DB, "SELECT nextAt FROM pending_recognition WHERE id=?1", [row_id])

  ours = fn -> Enum.filter(pending.(), &(&1 == [row_id])) end
  assert probe_rows.() == []
  runtime_monitor = Process.monitor(runtime)
  worker_monitor = Process.monitor(worker)
  Process.exit(owner, :kill)
  assert_receive {:DOWN, ^worker_monitor, :process, ^worker, _reason}, 30_000
  assert_receive {:DOWN, ^runtime_monitor, :process, ^runtime, _reason}, 30_000

  restarted =
    Enum.into(Supervisor.which_children(root), %{}, fn {id, pid, _, _} -> {id, pid} end)

  assert is_pid(restarted[DB]) and restarted[DB] != owner
  replacement = restarted[Tightbeam.RuntimeSupervisor]
  assert is_pid(replacement) and replacement != runtime

  # No activation or nudge from here: the root restart and the gateway's
  # owner binding are the only things that can wake the replacement worker.
  deadline = System.monotonic_time(:millisecond) + 15_000

  wait_for_replay = fn wait ->
    case {probe_rows.(), ours.()} do
      {[[1]], []} ->
        :ok

      _ ->
        assert System.monotonic_time(:millisecond) < deadline,
               "lost-signal row was not replayed by the replacement owner"

        Process.sleep(20)
        wait.(wait)
    end
  end

  wait_for_replay.(wait_for_replay)
  replacement_worker = :sys.get_state(restarted[DB]).retry
  assert replacement_worker != worker
  assert %{ready: true} = :sys.get_state(replacement_worker)
  # Settled once: one effect row, no pending row, and nothing more after a
  # further due interval.
  Process.sleep(500)
  assert probe_rows.() == [[1]]
  assert ours.() == []
  refute File.exists?(tripwire)
  :ok = Application.stop(:tightbeam)
  IO.puts("gateway recovery: replacement owner replayed the lost-signal row once")
  System.halt(0)
end

if owner_restart? do
  alias Tightbeam.{LaneManager, Ledger}

  state = fn seq ->
    {:ok, [[status]]} = DB.query(DB, "SELECT status FROM turns WHERE seq=?1", [seq])
    status
  end

  wait_for_status = fn wait, seq, status, deadline ->
    observed = state.(seq)

    if observed != status do
      assert System.monotonic_time(:millisecond) < deadline,
             "turn remained #{observed} instead of reaching #{status}"

      Process.sleep(20)
      wait.(wait, seq, status, deadline)
    end
  end

  enqueue = fn message ->
    {:ok, seq} =
      Ledger.enqueue(DB, %{
        session_key: key,
        message_id: message,
        origin: "user:recovery-admin",
        prompt: message
      })

    seq
  end

  abandoned = enqueue.("Abandoned by the database restart")
  assert {:ok, %{seq: ^abandoned}} = Ledger.claim_next(DB, key, "prior-lane-owner")
  epoch_query = "SELECT epoch, cleanShutdownAt FROM boot_epochs ORDER BY epoch"
  assert {:ok, epochs} = DB.query(DB, epoch_query)
  owner = Process.whereis(DB)
  runtime_monitor = Process.monitor(runtime)
  Process.exit(owner, :kill)

  assert_receive {:DOWN, ^runtime_monitor, :process, ^runtime, _reason}, 30_000

  restarted =
    Enum.into(Supervisor.which_children(root), %{}, fn {id, pid, _, _} -> {id, pid} end)

  assert is_pid(restarted[DB]) and restarted[DB] != owner
  replacement = restarted[Tightbeam.RuntimeSupervisor]
  assert is_pid(replacement) and replacement != runtime

  replacement_children =
    Map.new(Supervisor.which_children(replacement), fn {id, pid, _, _} -> {id, pid} end)

  replacement_listener = find_listener.(replacement_children)
  assert is_pid(replacement_listener) and replacement_listener != listener
  {:ok, {_address, replacement_port}} = ThousandIsland.listener_info(replacement_listener)
  http_ok_at.(replacement_port)

  assert {:ok, ^epochs} = DB.query(DB, epoch_query)

  wait_for_status.(
    wait_for_status,
    abandoned,
    "failed_unknown",
    System.monotonic_time(:millisecond) + 15_000
  )

  coordinator = replacement_children[Tightbeam.AdapterCoordinator]
  :ok = :sys.suspend(coordinator, 5_000)

  live =
    try do
      seq = enqueue.("Keep this turn running through the lane manager restart")
      :ok = LaneManager.ensure_lane(key)

      wait_for_status.(
        wait_for_status,
        seq,
        "running",
        System.monotonic_time(:millisecond) + 15_000
      )

      assert [{lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, key)
      assert %{current_seq: ^seq, task_pid: task} = :sys.get_state(lane, 5_000)
      assert is_pid(task) and Process.alive?(task)

      manager = replacement_children[LaneManager]
      monitor = Process.monitor(manager)
      Process.exit(manager, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^manager, :killed}, 5_000

      deadline = System.monotonic_time(:millisecond) + 5_000

      wait_for_manager = fn wait ->
        case Process.whereis(LaneManager) do
          pid when is_pid(pid) and pid != manager ->
            pid

          _ ->
            assert System.monotonic_time(:millisecond) < deadline, "lane manager did not restart"
            Process.sleep(20)
            wait.(wait)
        end
      end

      next_manager = wait_for_manager.(wait_for_manager)

      assert {LaneManager, ^next_manager, :worker, _} =
               List.keyfind(Supervisor.which_children(replacement), LaneManager, 0)

      assert [{^lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, key)
      assert %{current_seq: ^seq, task_pid: ^task} = :sys.get_state(lane, 5_000)
      assert Process.alive?(task)
      assert state.(seq) == "running"
      assert Process.whereis(DB) == restarted[DB]
      assert {:ok, ^epochs} = DB.query(DB, epoch_query)
      http_ok_at.(replacement_port)
      seq
    after
      :ok = :sys.resume(coordinator, 5_000)
    end

  wait_for_status.(
    wait_for_status,
    live,
    "delivered",
    System.monotonic_time(:millisecond) + 15_000
  )

  :ok = Tightbeam.TestSupport.OperatorAskFixture.ensure_work_item!(DB, "recovery-admin")
  work_item_id = Tightbeam.TestSupport.OperatorAskFixture.work_item("recovery-admin")

  assert {:ok, _} =
           DB.query(DB, "UPDATE work_items SET deliveryOwnerSessionKey=?1 WHERE id=?2", [
             key,
             work_item_id
           ])

  %{id: assignment_id} =
    Tightbeam.Assignments.__handle__(DB, "assign", %{
      verb: "assign",
      origin: "user:recovery-admin",
      principal: {:user, "recovery-admin"},
      session_key: key,
      target_role: nil,
      role_fallback: false,
      params: %{subject: "Review restart recovery", work_item_id: work_item_id}
    })

  {:decision_pending, request_id} =
    Tightbeam.Escalation.escalate(
      DB,
      %{
        verb: "attest",
        origin: key,
        principal: {:session, key},
        session_key: nil,
        params: %{assignment_id: assignment_id}
      },
      %{name: "restart-review", text: "review required"},
      %{question: "Approve the recovered gateway action?"}
    )

  deadline = System.monotonic_time(:millisecond) + 10_000

  wait_for_filing = fn wait ->
    assert {:ok, rows} =
             DB.query(
               DB,
               """
               SELECT e.status, e.occurrence, w.wakeId
               FROM rail_remedy_episodes e JOIN wakes w ON w.wakeId=e.producerKey
               WHERE e.statute='restart-filing' AND e.subject=?1 AND w.prompt=?2
               """,
               [request_id, "Review #{request_id}"]
             )

    case rows do
      [["live", 1, producer]] ->
        producer

      [] ->
        assert System.monotonic_time(:millisecond) < deadline, "filing remedy did not complete"
        Process.sleep(20)
        wait.(wait)
    end
  end

  producer = wait_for_filing.(wait_for_filing)

  assert {:ok, [[^producer]]} =
           DB.query(DB, "SELECT wakeId FROM wakes WHERE origin='remedy:restart-filing'")

  refute File.exists?(tripwire)
  :ok = Application.stop(:tightbeam)
  IO.puts("gateway recovery: replacement database owner completed one filing remedy")
  System.halt(0)
end

if recovery_probe? do
  Tightbeam.GatewayRecoveryFixture.check!(recovery, key, http_ok)
  assert Process.whereis(Tightbeam.Supervisor) == root
  assert children.() == before
  refute File.exists?(tripwire)
  :ok = Application.stop(:tightbeam)
  IO.puts("gateway recovery: guarded boot, peer service and reconciled original turn")
  System.halt(0)
end

if readiness_overload? do
  # A wake's turn checks out an adapter whose launch preflight meets an
  # overloaded database owner. The launch helper's boot-identity call runs
  # just before the preflight's launch-admission write, so the helper pauses
  # there while the owner is overloaded, then lets the write go.
  helper = Path.join([arena, "bin", "tightbeam"])
  real_helper = helper <> ".real"
  signal = Path.join(arena, "readiness-preflight-reached")
  release = Path.join(arena, "readiness-preflight-release")
  File.rename!(helper, real_helper)

  File.write!(helper, """
  #!/bin/sh
  if [ "$1" = boot-identity ]; then
    : > '#{signal}'
    while [ ! -e '#{release}' ]; do sleep 0.02; done
  fi
  exec '#{real_helper}' "$@"
  """)

  File.chmod!(helper, 0o755)

  # Close any adapter already running, so the recipient's turn starts a fresh
  # launch preflight, as the first turn after a gateway start does.
  coordinator = Process.whereis(Tightbeam.AdapterCoordinator)

  for {adapter_key, %{pid: pid}} <- :sys.get_state(coordinator).adapters, is_pid(pid) do
    assert :ok == Tightbeam.AdapterCoordinator.close_adapter(adapter_key)
  end

  %{wake_id: _} =
    Wakes.schedule(DB, %{
      session_key: key,
      origin: "process:tightbeam",
      prompt: "readiness overload wake",
      due_at: System.system_time(:millisecond),
      consumer: "prompt",
      target_gate: 1
    })

  :ok = Wakes.fire_due(Tightbeam.WakeScheduler)

  await = fn await, check, label, deadline ->
    case check.() do
      false ->
        if System.monotonic_time(:millisecond) >= deadline do
          turns =
            DB.query(
              DB,
              "SELECT seq, status, wakeId, error FROM turns WHERE sessionKey=?1",
              [key]
            )

          flunk("#{label}: #{inspect(turns)}")
        end

        Process.sleep(20)
        await.(await, check, label, deadline)

      result ->
        result
    end
  end

  await.(
    await,
    fn -> File.exists?(signal) end,
    "launch preflight never reached the helper",
    System.monotonic_time(:millisecond) + 30_000
  )

  owner = Process.whereis(DB)
  :ok = :sys.suspend(owner)

  for _ <- 1..128,
      do: send(owner, {:"$gen_call", {self(), make_ref()}, {:query, "SELECT 1", []}})

  assert DB.overloaded?(DB)

  try do
    File.write!(release, "")
    # The preflight's admission write now meets the overload.
    Process.sleep(500)
    assert DB.overloaded?(DB)
  after
    :ok = :sys.resume(owner)
  end

  # The wake reaches the recipient's only turn, possibly inside a notice batch.
  turn_status = fn ->
    {:ok, rows} = DB.query(DB, "SELECT status, error FROM turns WHERE sessionKey=?1", [key])

    case rows do
      [["delivered", _]] -> :delivered
      [[status, error]] when status in ["failed", "failed_unknown", "canceled"] -> {status, error}
      _ -> false
    end
  end

  assert :delivered ==
           await.(
             await,
             turn_status,
             "readiness overload wake was not delivered",
             System.monotonic_time(:millisecond) + 30_000
           )

  {:ok, [[1]]} = DB.query(DB, "SELECT COUNT(*) FROM turns WHERE sessionKey=?1", [key])
  refute File.exists?(tripwire)
  :ok = Application.stop(:tightbeam)
  IO.puts("full-runtime-overload: wake delivered after its adapter preflight met the overload")
  System.halt(0)
end

# Keep the scheduler at its boundary while recording one durable delivery.
:ok = :sys.suspend(Tightbeam.WakeScheduler)

wake =
  Wakes.schedule(DB, %{
    session_key: key,
    origin: "process:tightbeam",
    prompt: "overload durable wake",
    due_at: System.system_time(:millisecond),
    consumer: "prompt",
    target_gate: 1
  })

owner = Process.whereis(DB)
:ok = :sys.suspend(owner)

for _ <- 1..128,
    do: send(owner, {:"$gen_call", {self(), make_ref()}, {:query, "SELECT 1", []}})

assert DB.overloaded?(DB)

# This is the synchronous production entry in the failed independent review.
# Queue it first, so due delivery cannot mask which callback meets refusal.
nudge = Task.async(fn -> Wakes.nudge_matching(Tightbeam.WakeScheduler, 1) end)
:ok = :sys.resume(Tightbeam.WakeScheduler)
send(Tightbeam.HarnessHealth.RecoveryScheduler, :resume_due)
GenServer.cast(Tightbeam.HarklightWakes, {:origin_ready, key})
send(Tightbeam.WorkspaceCleanup, :drain)
GenServer.cast(Tightbeam.Productions.BubbleSweeper, {:recognize, 0})

try do
  for _ <- 1..10 do
    http_ok.()
    Process.sleep(30)
  end

  assert Process.alive?(root)
  assert children.() == before
  # A child whose init returned :ignore (FileHandleWatch where /proc is absent)
  # has no process to survive; every child that is running must still be alive.
  assert Enum.all?(before, fn {_id, pid} -> pid == :undefined or Process.alive?(pid) end)
  assert Task.yield(nudge, 0) == nil
  :ok = :sys.resume(owner)
  Task.await(nudge, 10_000)
  :ok = Wakes.fire_due(Tightbeam.WakeScheduler)
  deadline = System.monotonic_time(:millisecond) + 15_000

  wait = fn wait ->
    {:ok, rows} =
      DB.query(
        DB,
        "SELECT t.status FROM turns t JOIN wakes w ON w.deliveredTurnSeq=t.seq WHERE w.wakeId=?1",
        [wake.wake_id]
      )

    if rows != [["delivered"]] do
      assert System.monotonic_time(:millisecond) < deadline, inspect(rows)
      Process.sleep(25)
      wait.(wait)
    end
  end

  wait.(wait)
  :ok = Wakes.fire_due(Tightbeam.WakeScheduler)
  {:ok, [[1]]} = DB.query(DB, "SELECT COUNT(*) FROM turns WHERE sessionKey=?1", [key])
  assert children.() == before
  http_ok.()
  refute File.exists?(tripwire)
  IO.puts("full-runtime-overload: listener survived; durable wake delivered once")
after
  :sys.resume(owner)
end

# A service can restart for an unrelated reason during a refusal interval.
# Its initialization must wait, while the existing listener remains available.
for child <- [Wakes, Tightbeam.LaneManager, Tightbeam.HarnessHealth.RecoveryScheduler] do
  :ok = Supervisor.terminate_child(runtime, child)
  :ok = :sys.suspend(owner)

  for _ <- 1..128,
      do: send(owner, {:"$gen_call", {self(), make_ref()}, {:query, "SELECT 1", []}})

  assert DB.overloaded?(DB)
  restart = Task.async(fn -> Supervisor.restart_child(runtime, child) end)

  try do
    assert Task.yield(restart, 200) == nil
    http_ok.()
    assert Process.alive?(root)
    assert Process.alive?(listener)
  after
    :sys.resume(owner)
  end

  assert {:ok, restarted} = Task.await(restart, 10_000)
  assert Process.alive?(restarted)
  assert Process.whereis(Tightbeam.Supervisor) == root
  http_ok.()
end

IO.puts("full-runtime-overload: startup recovery waits without restart cascade")

Application.stop(:tightbeam)
