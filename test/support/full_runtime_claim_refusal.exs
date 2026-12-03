alias Tightbeam.{Boot, DB, Harness}

[payload, base | modes] = System.argv()
unassigned = Enum.any?(modes, &String.starts_with?(&1, "unassigned"))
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
:ok = GenServer.stop(db)
{:ok, candidate_law} = Tightbeam.Identity.learn!(base, "agentic-engineering", "test")
{:ok, _revision} = Tightbeam.Identity.publish_live!(base, candidate_law)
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
alias Tightbeam.{Model, Org, Ledger, SessionLane}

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

children = fn ->
  Supervisor.which_children(Tightbeam.RuntimeSupervisor)
  |> Map.new(fn {id, pid, _, _} -> {id, pid} end)
end

before = children.()
root = Process.whereis(Tightbeam.Supervisor)

http_ok = fn ->
  listener =
    Enum.find_value(children.(), fn
      {{Bandit, _}, pid} -> pid
      {Bandit, pid} -> pid
      _ -> nil
    end)

  assert is_pid(listener)
  {:ok, {_address, port}} = ThousandIsland.listener_info(listener)

  {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000)

  :ok =
    :gen_tcp.send(socket, "GET /version HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")

  {:ok, response} = :gen_tcp.recv(socket, 0, 2_000)
  :gen_tcp.close(socket)
  assert response =~ "HTTP/1.1 200"
end

http_ok.()

other = "agent:claim:sibling"

other_session =
  Org.create(DB, %{
    session_key: other,
    display_name: "Sibling",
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

# A test-only DB composition proxy injects a benign record-specific refusal
# inside the real writer's transaction, before commit. No event
# identity, custody state or production injection setting is changed.
{:ok, refusal_db} =
  Tightbeam.ClaimRefusalDB.start_link(
    db: DB,
    session_key: key,
    mode:
      if("inconclusive" in modes or unassigned,
        do: :inconclusive,
        else: if("captured-start" in modes, do: :captured_start, else: :local)
      )
  )

:sys.replace_state(Tightbeam.LaneManager, &%{&1 | db: refusal_db})

case Registry.lookup(Tightbeam.LaneRegistry, key) do
  [{pid, _}] -> :sys.replace_state(pid, &%{&1 | db: refusal_db})
  [] -> :ok
end

{:ok, _} =
  DB.transaction(DB, fn txn ->
    Tightbeam.DB.Txn.q(txn, """
    INSERT INTO work_items(id,ownerUserId,title,createdAt,createdByUser,state)
    VALUES ('claim-work','recovery-admin','Claim recovery',1,'recovery-admin','open')
    """)

    Tightbeam.DB.Txn.q(
      txn,
      """
      INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider,workItemId)
      VALUES ('claim-assignment','Recover queued claim',?1,'recovery-admin',1,'open','fixture','fixture_provider','claim-work')
      """,
      [key]
    )

    Tightbeam.DB.Txn.q(
      txn,
      """
      INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider,workItemId)
      VALUES ('other-assignment','Other work',?1,'recovery-admin',1,'open','fixture','fixture_provider','claim-work')
      """,
      [key]
    )
  end)

{:ok, _} =
  DB.transaction(DB, fn txn ->
    for {prompt, message_id} <- [
          {"failed head", "claim-first"},
          {"ordered successor", "claim-second"}
        ] do
      {:ok, _} =
        Tightbeam.Ledger.enqueue_in_txn(txn, %{
          session_key: key,
          message_id: message_id,
          origin: "user:recovery-admin",
          prompt: prompt,
          assignment_id:
            if(unassigned,
              do: nil,
              else:
                if(message_id == "claim-first", do: "claim-assignment", else: "other-assignment")
            )
        })
    end
  end)

if "unassigned-legacy" in modes do
  {:ok, [[legacy_seq]]} = DB.query(DB, "SELECT MIN(seq) FROM turns WHERE sessionKey=?1", [key])

  {:ok, _} =
    DB.query(DB, "UPDATE turn_lifecycle_epoch SET firstTurnSeq=?1 WHERE singleton=1", [
      legacy_seq + 1
    ])
end

Tightbeam.LaneManager.ensure_lane(key)

await = fn predicate ->
  Enum.reduce_while(1..400, nil, fn _, _ ->
    if predicate.(),
      do: {:halt, :ok},
      else:
        (
          Process.sleep(25)
          {:cont, nil}
        )
  end)
  |> then(&assert(&1 == :ok))
end

lane = fn k ->
  [{pid, _}] = Registry.lookup(Tightbeam.LaneRegistry, k)
  pid
end

await.(fn ->
  case Registry.lookup(Tightbeam.LaneRegistry, key) do
    [{pid, _}] -> is_map(GenServer.call(pid, :diagnostic_snapshot).claimFailure)
    [] -> false
  end
end)

failed_lane = lane.(key)

queued = fn ->
  DB.query(DB, "SELECT seq,status FROM turns WHERE sessionKey=?1 ORDER BY seq", [key])
end

{:ok, [[first, "queued"], [second, "queued"]]} = original = queued.()
assert first < second

# Use the authenticated public route for unassigned recovery, including its
# parameter decoding and normal dispatch audit. Only synthetic credentials exist.
{:ok, _} = Application.ensure_all_started(:inets)

resume_public = fn seq ->
  listener =
    Enum.find_value(children.(), fn
      {{Bandit, _}, pid} -> pid
      {Bandit, pid} -> pid
      _ -> nil
    end)

  {:ok, {_address, port}} = ThousandIsland.listener_info(listener)

  {:ok, {{_, status, _}, _, body}} =
    :httpc.request(
      :post,
      {~c"http://127.0.0.1:#{port}/agent/dispatch",
       [
         {~c"authorization", ~c"Bearer #{other_session.cli_token}"},
         {~c"x-tightbeam-cli-version",
          String.to_charlist(Tightbeam.CliCompatibility.required_version())}
       ], ~c"application/json",
       JSON.encode!(%{verb: "resume-claim", params: %{sessionKey: key, turnSeq: seq}})},
      [],
      []
    )

  assert status in [200, 400, 409, 422], to_string(body)
  JSON.decode!(to_string(body))
end

if unassigned do
  assert %{requiresReconciliation: true, seq: ^first} = Ledger.claim_hold(DB, key)
  refused = resume_public.(first)
  assert inspect(refused) =~ "claim_not_resumed"
  assert inspect(resume_public.(second)) =~ "claim_resume_mismatch"
else
  assert inspect(resume_public.(first)) =~ "claim_resume_mismatch"
end

if "inconclusive" in modes do
  assert %{requiresReconciliation: true, seq: ^first} = Ledger.claim_hold(DB, key)
  assert {:error, _} = SessionLane.retry_claim(key, "claim-assignment", first)
end

assert {:ok, [[nil, nil], [nil, nil]]} =
         DB.query(DB, "SELECT startedAt,owner FROM turns WHERE sessionKey=?1 ORDER BY seq", [key])

assert {:ok, [[0]]} =
         DB.query(
           DB,
           "SELECT count(*) FROM turn_lifecycle_events WHERE turnSeq IN (?1,?2) AND kind IN ('claimed','prompt_dispatched')",
           [first, second]
         )

original_diagnostic = Ledger.claim_hold(DB, key)

for _ <- 1..100 do
  SessionLane.nudge(key)
  SessionLane.repair(key, true)
end

assert lane.(key) == failed_lane
assert Ledger.claim_hold(DB, key) == original_diagnostic
assert queued.() == original
assert Process.whereis(Tightbeam.Supervisor) == root
assert children.() == before
http_ok.()
Tightbeam.Gateway.deliver_prompt(other, "user:recovery-admin", "sibling completes", db: DB)

await.(fn ->
  match?(
    {:ok, [["delivered"]]},
    DB.query(DB, "SELECT status FROM turns WHERE sessionKey=?1", [other])
  )
end)

assert queued.() == original
sibling_lane = lane.(other)
# Restart only the refused lane: boot/repair must retain the same durable queue
# and settle into a refusal again, not a supervisor restart loop.
Process.exit(failed_lane, :kill)

await.(fn ->
  case Registry.lookup(Tightbeam.LaneRegistry, key) do
    [{pid, _}] when pid != failed_lane ->
      is_map(GenServer.call(pid, :diagnostic_snapshot).claimFailure)

    _ ->
      false
  end
end)

assert queued.() == original
assert lane.(other) == sibling_lane
assert children.() == before
# A healthy assignment on this same holder cannot resume another assignment's
# head. A stale exact-sequence request cannot consume the successor either.
wrong_call = %{
  verb: "repair-assignment",
  origin: "user:recovery-admin",
  principal: {:user, "recovery-admin"},
  session_key: nil,
  params: %{
    assignment_id: "other-assignment",
    action: "resume",
    idempotency_key: "wrong-claim-recovery"
  }
}

assert %{ok: false, code: "claim_resume_mismatch"} = handlers["repair-assignment"].(wrong_call)
assert {:error, _} = SessionLane.retry_claim(key, "claim-assignment", second)
assert queued.() == original
# In the restart variant, reopen the same on-disk queue with the refusal
# still present. No new claim attempt may replace its original diagnostic.
original_hold = Ledger.claim_hold(DB, key)

if "restart" in modes do
  :ok = Application.stop(:tightbeam)
  {:ok, _} = Application.ensure_all_started(:tightbeam)
  Tightbeam.Readiness.await_settled()
  Tightbeam.LaneManager.ensure_lane(other)

  await.(fn ->
    case Registry.lookup(Tightbeam.LaneRegistry, key) do
      [{pid, _}] -> GenServer.call(pid, :diagnostic_snapshot).claimFailure == original_hold
      [] -> false
    end
  end)

  :sys.replace_state(lane.(key), &%{&1 | db: refusal_db})
  assert Ledger.claim_hold(DB, key) == original_hold
  assert queued.() == original
  http_ok.()
end

# From this point onward recovery must preserve these exact live processes.
root = Process.whereis(Tightbeam.Supervisor)
before = children.()
sibling_lane = lane.(other)

:ok =
  GenServer.call(
    refusal_db,
    {:mode, if("unassigned-uncertain" in modes, do: :uncertain_committed, else: :clear)}
  )

# Exercise the supported assignment repair handler, including replay.
repair_call = %{
  verb: "repair-assignment",
  origin: "user:recovery-admin",
  principal: {:user, "recovery-admin"},
  session_key: nil,
  params: %{
    assignment_id: "claim-assignment",
    action: "resume",
    idempotency_key: "claim-recovery"
  }
}

if unassigned do
  result = resume_public.(first)
  expected_principal = "session:" <> other

  assert {:ok, [[^expected_principal]]} =
           DB.query(
             DB,
             "SELECT principal FROM events WHERE sessionKey=?1 AND verb='resume-claim-committed' AND json_extract(payload,'$.turnSeq')=?2",
             [key, first]
           )

  if "unassigned-uncertain" in modes do
    assert %{
             "error" => %{
               "code" => "claim_outcome_unknown",
               "disposition" => "reconciliation_required",
               "turnStatus" => "failed_unknown",
               "turnSeq" => ^first
             }
           } = result

    replay = resume_public.(first)

    assert Map.delete(result["error"], "alreadyResumed") ==
             Map.delete(replay["error"], "alreadyResumed")

    assert replay["error"]["alreadyResumed"] == true

    assert {:ok, [["failed_unknown"]]} =
             DB.query(DB, "SELECT status FROM turns WHERE seq=?1", [first])

    assert {:ok, [[0]]} =
             DB.query(
               DB,
               "SELECT count(*) FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='prompt_dispatched'",
               [first]
             )

    assert children.() == before
    assert lane.(other) == sibling_lane
    http_ok.()
    IO.puts("full-runtime-claim: uncertain resume reconciled consistently without runner")
    :ok = Application.stop(:tightbeam)
    System.halt(0)
  end

  assert %{
           "result" => %{
             "ok" => true,
             "turnSeq" => ^first,
             "alreadyResumed" => false,
             "disposition" => "claim_committed",
             "principal" => ^expected_principal
           }
         } = result

  assert %{
           "result" => %{
             "ok" => true,
             "turnSeq" => ^first,
             "alreadyResumed" => true,
             "disposition" => "claim_committed",
             "principal" => ^expected_principal
           }
         } = resume_public.(first)
else
  assert %{ok: true, action: "resume"} = repaired = handlers["repair-assignment"].(repair_call)
  assert handlers["repair-assignment"].(repair_call) == repaired
end

await.(fn -> match?({:ok, [[_, "delivered"], [_, "delivered"]]}, queued.()) end)

{:ok, [[first_started, first_ended], [second_started, _]]} =
  DB.query(DB, "SELECT startedAt,endedAt FROM turns WHERE sessionKey=?1 ORDER BY seq", [key])

assert first_started <= first_ended
assert first_ended <= second_started
assert Process.whereis(Tightbeam.Supervisor) == root
assert lane.(other) == sibling_lane
assert children.() == before
http_ok.()
# The exact queued rows are retained: no replacement or duplicate turn is created.
assert {:ok, [[^first, "delivered"], [^second, "delivered"]]} = queued.()

if "unassigned-legacy" in modes do
  assert {:ok, [[0]]} =
           DB.query(DB, "SELECT count(*) FROM turn_lifecycle_events WHERE turnSeq=?1", [first])

  assert {:ok, [[1]]} =
           DB.query(
             DB,
             "SELECT count(*) FROM events WHERE sessionKey=?1 AND verb='resume-claim-committed' AND json_extract(payload,'$.turnSeq')=?2",
             [key, first]
           )
else
  assert {:ok, [[^first, 1], [^second, 1]]} =
           DB.query(
             DB,
             "SELECT turnSeq,count(*) FROM turn_lifecycle_events WHERE turnSeq IN (?1,?2) AND kind='claimed' GROUP BY turnSeq ORDER BY turnSeq",
             [first, second]
           )
end

assert is_nil(GenServer.call(lane.(key), :diagnostic_snapshot).claimFailure)

assert {:ok, [[nil], [nil]]} =
         DB.query(DB, "SELECT error FROM turns WHERE sessionKey=?1 ORDER BY seq", [key])

refute File.exists?(tripwire)

IO.puts(
  "full-runtime-claim: refusal contained; sibling completed; ordered recovery without gateway restart"
)

:ok = Application.stop(:tightbeam)
