defmodule Tightbeam.AccountSelectionTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    AccountSelection,
    DB,
    HarnessHealth,
    Ledger,
    Org,
    ProviderAccounts,
    Schema,
    Wakes
  }

  alias Tightbeam.HarnessHealth.{FenceProbe, RecoveryCheck}
  alias Tightbeam.RowReactions.Snapshot

  setup do
    db = start_supervised!({DB, path: ":memory:", name: :account_selection_fixture})
    previous = Application.fetch_env(:tightbeam, :provider_accounts_enabled)
    Application.put_env(:tightbeam, :provider_accounts_enabled, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :provider_accounts_enabled, value)
        :error -> Application.delete_env(:tightbeam, :provider_accounts_enabled)
      end
    end)

    :ok = Schema.ensure_all(db)
    %{db: db, now: 2_000_000}
  end

  test "capacity sees limit evidence only after commit", %{db: db, now: now} do
    Process.register(self(), Tightbeam.Capacity.Service)
    id = account(db, "Observed")

    assert {:error, %RuntimeError{message: "fixture rollback"}} =
             DB.transaction(db, fn txn ->
               AccountSelection.record_exhaustion_in_txn(
                 txn,
                 id,
                 now,
                 "authoritative-provider",
                 nil,
                 nil
               )

               raise "fixture rollback"
             end)

    assert ProviderAccounts.limits(db, id) == []
    refute_received {:"$gen_cast", {:account_changed, _, :limit_observed}}

    assert {:ok, :ok} =
             DB.transaction(
               db,
               &AccountSelection.record_exhaustion_in_txn(
                 &1,
                 id,
                 now,
                 "authoritative-provider",
                 nil,
                 nil
               )
             )

    assert_receive {:"$gen_cast", {:account_changed, ^id, :limit_observed}}
    assert [%{"observedAt" => ^now}] = ProviderAccounts.limits(db, id)
    refute_received {:"$gen_cast", {:account_changed, _, :limit_observed}}
  end

  test "chooses fresh headroom before unknowns and excludes only account-scope exhaustion", %{
    db: db,
    now: now
  } do
    current = account(db, "Current")
    unknown = account(db, "Unknown")
    full = account(db, "Full")
    first_reset = account(db, "Early reset")
    later = account(db, "Later reset")

    window(db, full, "primary", "account", 100, now + 60_000, now)
    window(db, first_reset, "primary", "account", 75, now + 120_000, now)
    window(db, first_reset, "additional:unnamed:1", "model", 100, now + 60_000, now)
    window(db, later, "primary", "account", 20, now + 240_000, now)

    assert choose(db, current, now) == first_reset

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               AccountSelection.record_exhaustion_in_txn(
                 txn,
                 first_reset,
                 now,
                 "usage_limit",
                 1,
                 nil
               )
             end)

    assert choose(db, current, now) == later
    assert {:ok, :ok} = ProviderAccounts.set_enabled(db, later, false)
    assert choose(db, current, now) == unknown
  end

  test "an assumed clear followed by a re-hit keeps the standing identity", %{db: db, now: now} do
    id = account(db, "Re-hit")
    assert {:ok, {:ok, _}} = ProviderAccounts.use_account(db, id, 0)

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               AccountSelection.record_exhaustion_in_txn(txn, id, now, "usage_limit", nil, nil)
             end)

    [first] = ProviderAccounts.limits(db, id)
    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               AccountSelection.clear_limit_in_txn(txn, first["id"], now + 1, "assumed_expiry")
             end)

    {seq, _} = enqueue_turn(db, "assumed-rehit")
    assert {:ok, %{seq: ^seq, account_id: ^id}} = Ledger.claim_next(db, "assumed-rehit", "lane", true)
    observed = System.system_time(:millisecond)

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               AccountSelection.record_exhaustion_in_txn(txn, id, observed, "usage_limit", seq, nil)
             end)

    rehit = Enum.find(ProviderAccounts.limits(db, id), &is_nil(&1["clearedAt"]))
    assert rehit["id"] != first["id"]
    assert rehit["standingId"] == first["standingId"]

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               AccountSelection.clear_limit_in_txn(txn, rehit["id"], observed + 1, "probe_succeeded")
               AccountSelection.record_exhaustion_in_txn(txn, id, observed + 2, "usage_limit", nil, nil)
             end)

    new_limit = Enum.find(ProviderAccounts.limits(db, id), &is_nil(&1["clearedAt"]))
    assert new_limit["standingId"] != rehit["standingId"]
  end

  test "a reading started before the latest proof cannot clear it", %{db: db, now: now} do
    id = account(db, "One")

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               AccountSelection.record_exhaustion_in_txn(
                 txn,
                 id,
                 now,
                 "usage_limit",
                 1,
                 now + 120_000
               )

               AccountSelection.record_exhaustion_in_txn(txn, id, now + 10, "usage_limit", 2, nil)
             end)

    assert [%{"observedAt" => ^now, "resetSource" => "provider_stated"}] =
             ProviderAccounts.limits(db, id)

    window(db, id, "primary", "account", 80, now + 120_000, now + 5)

    assert {:ok, 0} =
             DB.transaction(db, &AccountSelection.clear_from_reading_in_txn(&1, id, now + 20))

    assert {:ok, []} =
             DB.query(
               db,
               "UPDATE capacity_windows SET readAttemptAt=?2, observedAt=?2 WHERE accountId=?1",
               [id, now + 15]
             )

    assert {:ok, 1} =
             DB.transaction(db, &AccountSelection.clear_from_reading_in_txn(&1, id, now + 20))
  end

  test "switches only with opt-in and a failure of the currently serving account", %{
    db: db,
    now: now
  } do
    first = account(db, "First")
    second = account(db, "Second")
    third = account(db, "Third")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)

    decision = fn failed, at ->
      DB.transaction(
        db,
        &AccountSelection.exhausted_in_txn(
          &1,
          "codex",
          "fixture-host",
          failed,
          at,
          "usage_limit",
          1,
          nil
        )
      )
    end

    assert {:ok, :legacy} = decision.(first, now)
    assert ProviderAccounts.limits(db, first) == []
    assert :ok = Tightbeam.Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("codex"), "on")
    assert {:ok, :switched} = decision.(first, now + 1)

    assert %{"accountId" => next, "previousAccountId" => ^first} =
             ProviderAccounts.serving(db, "codex", "fixture-host")

    assert next in [second, third]
    assert {:ok, :late_failure} = decision.(first, now + 2)

    assert %{"accountId" => ^next, "revision" => 2} =
             ProviderAccounts.serving(db, "codex", "fixture-host")
  end

  test "a failed turn replays once on each eligible account before opening a fence", %{db: db} do
    first = account(db, "First")
    second = account(db, "Second")
    third = account(db, "Third")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)
    :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("codex"), "on")
    now = System.system_time(:millisecond)
    window(db, second, "primary", "account", 60, now + 60_000, now)
    {original, message_id} = enqueue_turn(db, "fixture")

    for id <- [first, second, third] do
      {:ok, claimed} = Ledger.claim_next(db, "fixture", "fixture-lane", true)
      assert claimed.account_id == id
      if id == first, do: assert(claimed.seq == original)
      fail_turn(db, "fixture", claimed)

      assert {:ok, 0} =
               DB.transaction(db, &Wakes.redeliver_account_switch_in_txn(&1, claimed.seq))

      if id != third do
        assert_no_fence(db)
      end
    end

    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM harness_health_incidents")
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM harness_park_fences")

    assert {:ok, [[^first], [^second], [^third]]} =
             DB.query(
               db,
               "SELECT accountId FROM turns WHERE status='failed' AND messageId=?1 ORDER BY seq",
               [message_id]
             )

    assert {:ok, [[0]]} =
             DB.query(db, "SELECT COUNT(*) FROM turns WHERE status='queued' AND messageId=?1", [
               message_id
             ])

    assert {:ok, [[3, 2]]} =
             DB.query(
               db,
               "SELECT COUNT(*),COUNT(redeliveryTurnSeq) FROM account_turn_limit_attempts"
             )
  end

  test "late failures keep the usable selection and leave prompt wakes to their own retry", %{
    db: db
  } do
    first = account(db, "First")
    second = account(db, "Second")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)
    :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("codex"), "on")

    missed =
      for {session_key, wake?} <- [{"initial", false}, {"late", false}, {"late-wake", true}] do
        {_seq, message_id} = enqueue_turn(db, session_key, wake?)
        {:ok, claimed} = Ledger.claim_next(db, session_key, "fixture-lane", true)
        assert claimed.account_id == first
        {session_key, claimed, message_id}
      end

    Enum.each(missed, fn {session_key, turn, _} ->
      fail_turn(db, session_key, turn)
      assert_no_fence(db)
    end)

    assert %{"accountId" => ^second, "revision" => 2} =
             ProviderAccounts.serving(db, "codex", "fixture-host")

    for {session_key, turn, message_id} <- missed do
      if session_key == "late-wake" do
        assert {:ok, [[retry]]} =
                 DB.query(
                   db,
                   "SELECT retryWakeId FROM wake_retry_attempts WHERE sourceTurnSeq=?1",
                   [
                     turn.seq
                   ]
                 )

        assert is_binary(retry)

        assert {:ok, [[0]]} =
                 DB.query(
                   db,
                   "SELECT COUNT(*) FROM turns WHERE sessionKey=?1 AND status='queued'",
                   [
                     session_key
                   ]
                 )
      else
        assert {:ok, %{account_id: ^second, message_id: ^message_id}} =
                 Ledger.claim_next(db, session_key, "fixture-lane", true)
      end
    end
  end

  for harness <- ~w(claude codex) do
    test "#{harness} delivers queued work and the exact failed source once on a sticky successor", %{
      db: db
    } do
      harness = unquote(harness)
      first = account(db, "First", harness)
      second = account(db, "Second", harness)
      assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)
      :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key(harness), "on")

      {original, failed_message} = enqueue_turn(db, "quota-failed", false, harness)
      {queued_seq, queued_message} = enqueue_turn(db, "quota-queued", false, harness)

      assert {:ok, %{seq: ^original, account_id: ^first} = failed} =
               Ledger.claim_next(db, "quota-failed", "fixture-lane", true)

      fail_turn(db, "quota-failed", failed)
      assert_no_fence(db)

      assert {:ok, %{seq: ^queued_seq, account_id: ^second} = queued} =
               Ledger.claim_next(db, "quota-queued", "fixture-lane", true)

      assert {:ok, %{account_id: ^second, message_id: ^failed_message} = replay} =
               Ledger.claim_next(db, "quota-failed", "fixture-lane", true)

      now = System.system_time(:millisecond)
      [standing] = ProviderAccounts.limits(db, first)

      assert {:ok, :ok} =
               DB.transaction(
                 db,
                 &AccountSelection.clear_limit_in_txn(&1, standing["id"], now, "probe_succeeded")
               )

      deliver_turn(db, "quota-queued", queued, now)
      deliver_turn(db, "quota-failed", replay, now)

      assert %{"accountId" => ^second, "revision" => 2} =
               ProviderAccounts.serving(db, harness, "fixture-host")

      assert {:ok, [[^first, "failed"], [^second, "delivered"]]} =
               DB.query(db, "SELECT accountId,status FROM turns WHERE messageId=?1 ORDER BY seq", [
                 failed_message
               ])

      assert {:ok, [[^second, "delivered"]]} =
               DB.query(db, "SELECT accountId,status FROM turns WHERE messageId=?1 ORDER BY seq", [
                 queued_message
               ])
    end
  end

  test "switch replay checks the serving account at claim after a manual reselection", %{db: db} do
    first = account(db, "First")
    second = account(db, "Second")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)
    :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("codex"), "on")

    {_seq, message_id} = enqueue_turn(db, "replay", false)
    assert {:ok, %{account_id: ^first} = failed} =
             Ledger.claim_next(db, "replay", "fixture-lane", true)

    fail_turn(db, "replay", failed)
    assert %{"accountId" => ^second, "revision" => 2} =
             ProviderAccounts.serving(db, "codex", "fixture-host")

    assert {:ok, {:ok, 3}} = ProviderAccounts.use_account(db, first, 2)
    assert :held = Ledger.claim_next(db, "replay", "fixture-lane", true)

    {ordinary, _} = enqueue_turn(db, "ordinary", false)
    assert {:ok, %{seq: ^ordinary, account_id: ^first}} =
             Ledger.claim_next(db, "ordinary", "fixture-lane", true)

    assert {:ok, {:ok, 4}} = ProviderAccounts.use_account(db, second, 3)
    assert {:ok, %{account_id: ^second, message_id: ^message_id}} =
             Ledger.claim_next(db, "replay", "fixture-lane", true)
  end

  test "Claude keeps a confirmed rejection on its original login", %{db: db} do
    first = account(db, "First", "claude")
    second = account(db, "Second", "claude")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)
    :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("claude"), "on")

    %{"signedInAt" => epoch} = ProviderAccounts.get(db, first)
    assert :switched = HarnessHealth.confirm_account_login_unusable(db, first, epoch)
    assert %{"accountId" => ^second} = ProviderAccounts.serving(db, "claude", "fixture-host")

    assert %{"loginState" => "needs_sign_in", "loginReason" => "rejected_by_provider"} =
             ProviderAccounts.get(db, first)

    assert %{"loginState" => "signed_in"} = ProviderAccounts.get(db, second)
    assert_no_fence(db)
  end

  test "a shared API key replacement requests its own fenced probe without joining rotation", %{
    db: db
  } do
    assert {:ok, :ok} =
             ProviderAccounts.record_existing_shared(
               db,
               "fixture-host",
               :openai,
               :codex,
               :subscription,
               "signed_in",
               "ok",
               1
             )

    first = ProviderAccounts.shared_id(db, "codex", "fixture-host")
    alternate = account(db, "Alternate")
    enqueue_turn(db, "api-recovery")
    :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("codex"), "on")
    at = System.system_time(:millisecond)

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               AccountSelection.record_exhaustion_in_txn(
                 txn,
                 first,
                 at - 1,
                 "authoritative-provider",
                 nil,
                 nil
               )
             end)

    park = {:codex, "shared", "fixture-host"}

    assert {:ok, :ok} =
             DB.transaction(db, &Tightbeam.HarnessProcess.begin_route_park_in_txn(&1, park))

    assert {:ok, :ok} =
             ProviderAccounts.mark_signed_in(
               db,
               first,
               %{"identityReason" => "not_exposed_by_provider"},
               :api_key
             )

    assert {:ok, [check]} =
             DB.transaction(
               db,
               &FenceProbe.claim_due_in_txn(&1, System.system_time(:millisecond))
             )

    assert %{"accountId" => ^first, "sharedAccount" => "shared"} = check.route

    assert {:ok, :released} =
             DB.transaction(
               db,
               &FenceProbe.finish_in_txn(&1, check, :succeeded, System.system_time(:millisecond))
             )

    refute Tightbeam.HarnessProcess.parked?(db, park)
    assert [%{"clearedAt" => nil}] = ProviderAccounts.limits(db, first)
    assert choose(db, nil, System.system_time(:millisecond)) == alternate

    assert {:ok, :legacy} =
             DB.transaction(
               db,
               &AccountSelection.exhausted_in_txn(
                 &1,
                 "codex",
                 "fixture-host",
                 first,
                 at,
                 "authoritative-provider",
                 1,
                 nil
               )
             )
  end

  test "a success clears only its own account's limit and only if claimed after proof", %{db: db} do
    first = account(db, "First")
    second = account(db, "Second")
    :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("codex"), "on")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, second, 0)
    {_seq, _message} = enqueue_turn(db, "other-account")
    {:ok, other} = Ledger.claim_next(db, "other-account", "fixture-lane", true)
    assert other.account_id == second
    assert {:ok, {:ok, 2}} = ProviderAccounts.use_account(db, first, 1)
    assert {:ok, :ok} = ProviderAccounts.set_enabled(db, second, false)

    {_seq, _message} = enqueue_turn(db, "older")
    {:ok, older} = Ledger.claim_next(db, "older", "fixture-lane", true)
    {_seq, _message} = enqueue_turn(db, "failure")
    {:ok, failure} = Ledger.claim_next(db, "failure", "fixture-lane", true)
    fail_turn(db, "failure", failure)
    [%{"observedAt" => observed_at, "clearedAt" => nil}] = ProviderAccounts.limits(db, first)

    # Turning off future automatic switches must not make existing account
    # evidence releasable by an unrelated login.
    :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("codex"), "off")

    for {session_key, turn, started_at} <- [
          {"other-account", other, observed_at + 1},
          {"older", older, observed_at - 1}
        ] do
      deliver_turn(db, session_key, turn, started_at)
      assert [%{"clearedAt" => nil}] = ProviderAccounts.limits(db, first)
      assert {:ok, [["open"]]} = DB.query(db, "SELECT state FROM harness_health_incidents")
    end

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               Tightbeam.HarnessProcess.complete_proven_park_in_txn(
                 txn,
                 {:codex, "shared", "fixture-host"}
               )
             end)

    {_seq, _message} = enqueue_turn(db, "after-proof")
    {:ok, later} = Ledger.claim_next(db, "after-proof", "fixture-lane", true)
    deliver_turn(db, "after-proof", later, observed_at + 1)
    assert [%{"clearCause" => "turn_succeeded"}] = ProviderAccounts.limits(db, first)
    assert {:ok, [["resolved"]]} = DB.query(db, "SELECT state FROM harness_health_incidents")
  end

  test "an account probe releases only that account and a legacy check cannot clear its incident",
       %{
         db: db,
         now: old
       } do
    first = account(db, "First")
    other = account(db, "Other")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)
    :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("codex"), "on")

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               AccountSelection.record_exhaustion_in_txn(txn, other, old, "usage_limit", -1, nil)
             end)

    {_seq, _message} = enqueue_turn(db, "fixture")
    {:ok, turn} = Ledger.claim_next(db, "fixture", "fixture-lane", true)
    fail_turn(db, "fixture", turn)
    assert {:ok, [[incident_id]]} = DB.query(db, "SELECT id FROM harness_health_incidents")
    :ok = RecoveryCheck.ensure_schema(db)

    assert {:ok, {:resolved, %{account_slot: slot}, _}} =
             DB.transaction(db, fn txn ->
               now = System.system_time(:millisecond)
               :ok = AccountSelection.request_probe_in_txn(txn, other, now)

               assert [[^now]] =
                        DB.Txn.q(
                          txn,
                          "SELECT dueAt FROM harness_health_recovery_schedules WHERE holdId=?1",
                          [incident_id]
                        )

               hold = Snapshot.harness_health_hold(txn, incident_id)
               [legacy] = hold["routes"]
               [account] = RecoveryCheck.cycle_routes_in_txn(txn, hold, "cycle")
               assert account["accountId"] == other
               assert account["model"] == legacy["model"]
               assert RecoveryCheck.route_key(account) != RecoveryCheck.route_key(legacy)

               record_probe!(txn, incident_id, "cycle", legacy, now)

               assert :already_healthy =
                        HarnessHealth.resolve_recovery_cycle_in_txn(
                          txn,
                          incident_id,
                          "cycle",
                          now
                        )

               record_probe!(txn, incident_id, "stale-cycle", account, old)

               assert :already_healthy =
                        HarnessHealth.resolve_recovery_cycle_in_txn(
                          txn,
                          incident_id,
                          "stale-cycle",
                          now
                        )

               bound =
                 account
                 |> Map.put("model", "compactor-bound-model")
                 |> Map.delete("servingRevision")

               bound_hold = Map.put(hold, "routes", [bound])
               [bound] = RecoveryCheck.cycle_routes_in_txn(txn, bound_hold, "cycle")
               assert bound["accountId"] == other
               assert bound["accountVersion"] == account["accountVersion"]
               assert bound["servingRevision"] == account["servingRevision"]
               assert bound["model"] == "compactor-bound-model"

               mixed = Map.put(hold, "routes", [legacy, bound])
               mixed_routes = RecoveryCheck.cycle_routes_in_txn(txn, mixed, "cycle")
               assert bound in mixed_routes
               assert account in mixed_routes
               assert length(mixed_routes) == 2

               record_probe!(txn, incident_id, "cycle", bound, now)
               HarnessHealth.resolve_recovery_cycle_in_txn(txn, incident_id, "cycle", now)
             end)

    assert ProviderAccounts.get(db, other)["slot"] == slot
    assert [%{"clearedAt" => nil}] = ProviderAccounts.limits(db, first)
    assert [%{"clearCause" => "probe_succeeded"}] = ProviderAccounts.limits(db, other)
    assert %{"accountId" => ^other} = ProviderAccounts.serving(db, "codex", "fixture-host")
    refute Tightbeam.HarnessProcess.parked?(db, {:codex, "shared", "fixture-host"})
  end

  @tag :tmp_dir
  test "the probe runs its native command under the owning slot lease", %{db: db, tmp_dir: base} do
    alias Tightbeam.{AccountWriter, Harness.RecoveryProbe, Harness.Support, Homes, Placement}

    host = Placement.local_host_name()

    {:ok, %{"id" => id, "slot" => slot}} =
      ProviderAccounts.onboarding_target(db, host, "anthropic", "claude", "new", "Probe")

    assert :ok = ProviderAccounts.ensure_home_schema(db)
    slot_home = Homes.home_path(base, host, :claude, slot)
    home = Homes.login_home(slot_home, "probe-fixture")

    assert {:ok, :ok} =
             ProviderAccounts.mark_signed_in(
               db,
               id,
               %{"identityReason" => "not_checked"},
               :subscription,
               %{epoch: "probe-fixture", path: home}
             )

    lock = Homes.account_writer_lock(slot_home)
    bin = Path.join(base, "bin")
    binary = Path.join(bin, "fixture-claude")
    File.mkdir_p!(bin)
    File.mkdir_p!(home)

    File.write!(
      Tightbeam.Credentials.credential_path(home, :anthropic),
      JSON.encode!(%{claudeAiOauth: %{accessToken: "synthetic-probe-token"}})
    )

    selected =
      JSON.encode!(%{
        command: [binary],
        executable: binary,
        source: "override",
        supported: true,
        pinned: true
      })
    node = Path.join(bin, "node")
    darwin? = :os.type() == {:unix, :darwin}
    native_node = darwin? && System.find_executable("node")

    recovery_command =
      if darwin?, do: ~s(exec #{Support.shell_quote(native_node)} "$@"), else: "exit 64"

    executable!(node, """
    case "$1" in
      -p) printf '%s\n' #{Support.shell_quote(node)} ;;
      -e)
        if [ "$3" = -- ]; then
          #{recovery_command}
        else
          printf 'tightbeam-node-ready\n%s' #{Support.shell_quote(selected)}
        fi
        ;;
      *) exit 64 ;;
    esac
    """)

    executable!(Path.join(bin, "tightbeam"), """
    [ "$1" = harness-exec ] && [ "$4" = --writer-lock ] &&
      [ "$5" = #{Support.shell_quote(lock)} ] && [ "$6" = --writer-receipt ] || exit 71
    lease="$3"
    receipt="$7"
    shift 8
    touch #{Support.shell_quote(Path.join(home, "writer-live"))}
    "$@"
    code=$?
    rm -f #{Support.shell_quote(Path.join(home, "writer-live"))}
    mkdir -p "$(dirname "$receipt")"
    printf 'tightbeam-account-writer-v1\t%s\t%s\n' "$lease" "$code" > "$receipt"
    exit "$code"
    """)

    quoted_home = Support.shell_quote(home)

    probe_environment =
      if darwin?,
        do: ~s([ "$HOME" != #{quoted_home} ] && [ "$CLAUDE_CODE_OAUTH_TOKEN" = synthetic-probe-token ]),
        else: ~s([ "$HOME" = #{quoted_home} ])

    executable!(binary, """
    [ "$CLAUDE_CONFIG_DIR" = "$HOME" ] && [ -f #{quoted_home}/writer-live ] || exit 72
    if [ "$1" = --help ]; then
      [ "$HOME" = #{quoted_home} ] || exit 72
      echo '-p --tools --model --safe-mode --strict-mcp-config --no-session-persistence --output-format'
    else
      #{probe_environment} || exit 72
      touch #{quoted_home}/probed
    fi
    """)

    route = %{
      "harness" => "claude",
      "host" => host,
      "model" => "fixture-model",
      "sharedAccount" => slot,
      "accountId" => id,
      "accountVersion" => ProviderAccounts.get(db, id)["rowVersion"]
    }

    key = "claude:#{slot}@#{host}"
    assert {:ok, {:ok, lease}} = AccountWriter.reserve(db, key)
    assert {:inconclusive, _} = RecoveryProbe.run_route(base, db, route, 5_000)
    refute File.exists?(Path.join(home, "probed"))
    assert {:ok, true} = AccountWriter.settle(db, key, lease)

    assert {:succeeded, nil} = RecoveryProbe.run_route(base, db, route, 5_000)
    assert File.exists?(Path.join(home, "probed"))
    refute File.exists?(Path.join(Homes.home_path(base, host, :claude), "probed"))
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM account_writer_leases")
  end

  defp executable!(path, script) do
    File.write!(path, "#!/bin/sh\n" <> script)
    File.chmod!(path, 0o700)
  end

  test "switch-on, manual selection, and sign-in queue account probes only under a fence", %{
    db: db
  } do
    first = account(db, "First")
    second = account(db, "Second")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)
    assert {:ok, []} = DB.query(db, "SELECT accountId FROM account_recovery_due")

    park = {:codex, "shared", "fixture-host"}

    assert {:ok, :ok} =
             DB.transaction(db, &Tightbeam.HarnessProcess.begin_route_park_in_txn(&1, park))

    assert {:ok, :changed} =
             DB.transaction(db, &AccountSelection.set_switching_in_txn(&1, "codex", "on", false))

    assert {:ok, []} = DB.query(db, "SELECT accountId FROM account_recovery_due")

    assert {:ok, :changed} =
             DB.transaction(db, &AccountSelection.set_switching_in_txn(&1, "codex", "off", true))

    assert {:ok, :changed} =
             DB.transaction(db, &AccountSelection.set_switching_in_txn(&1, "codex", "on", true))

    assert {:ok, [[^second]]} = DB.query(db, "SELECT accountId FROM account_recovery_due")
    assert %{"accountId" => ^first} = ProviderAccounts.serving(db, "codex", "fixture-host")

    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 1)
    third = account(db, "Third")
    assert {:ok, due} = DB.query(db, "SELECT accountId FROM account_recovery_due")
    assert Enum.sort(due) == Enum.sort([[first], [second], [third]])
  end

  test "a route-wide park with no incident resumes held work without replay", %{db: db} do
    first = account(db, "First")
    other = account(db, "Other")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)
    {old, _message_id} = enqueue_turn(db, "fixture")
    {:ok, turn} = Ledger.claim_next(db, "fixture", "fixture-lane", true)
    assert :ok = Ledger.finish(db, old, "failed", "previous limit", owner_lease: turn.owner_lease)

    assert {:ok, :ok} =
             DB.transaction(
               db,
               &Wakes.record_health_redelivery_source_in_txn(&1, old, "rate-limit-dead")
             )

    {:ok, queued} =
      Ledger.enqueue(db, %{
        session_key: "fixture",
        origin: "user:fixture",
        message_id: "held",
        prompt: "held work"
      })

    key = {:codex, "shared", "fixture-host"}

    assert {:ok, :ok} =
             DB.transaction(db, &Tightbeam.HarnessProcess.begin_route_park_in_txn(&1, key))

    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 1)
    assert :held = Ledger.claim_next(db, "fixture", "fixture-lane", true)

    assert {:ok, [old_check]} =
             DB.transaction(
               db,
               &FenceProbe.claim_due_in_txn(&1, System.system_time(:millisecond))
             )

    assert old_check.route["model"] == "fixture-model"

    assert {:ok, {:ok, 2}} = ProviderAccounts.use_account(db, other, 1)

    assert {:ok, :held} =
             DB.transaction(
               db,
               &FenceProbe.finish_in_txn(
                 &1,
                 old_check,
                 :succeeded,
                 System.system_time(:millisecond)
               )
             )

    assert Tightbeam.HarnessProcess.parked?(db, key)

    assert {:ok, [check]} =
             DB.transaction(
               db,
               &FenceProbe.claim_due_in_txn(&1, System.system_time(:millisecond))
             )

    assert check.route["accountId"] == other

    assert {:ok, :released} =
             DB.transaction(
               db,
               &FenceProbe.finish_in_txn(&1, check, :succeeded, System.system_time(:millisecond))
             )

    refute Tightbeam.HarnessProcess.parked?(db, key)
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM harness_health_incidents")

    assert {:ok, [[nil]]} =
             DB.query(db, "SELECT redeliveryTurnSeq FROM health_redelivery_attempts")

    assert {:ok, [[2]]} = DB.query(db, "SELECT COUNT(*) FROM turns")

    assert {:ok, %{seq: ^queued, account_id: ^other}} =
             Ledger.claim_next(db, "fixture", "fixture-lane", true)
  end

  defp record_probe!(txn, incident_id, cycle_id, route, at) do
    key = RecoveryCheck.route_key(route)

    DB.Txn.q(
      txn,
      """
      INSERT INTO harness_health_recovery_checks
        (holdId,cycleId,routeKey,routeJson,harness,host,sharedAccount,model,startedAt,finishedAt,
         outcome,eventId,org)
      VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?9,'succeeded',?10,'fixture')
      """,
      [
        incident_id,
        cycle_id,
        key,
        JSON.encode!(route),
        route["harness"],
        route["host"],
        route["sharedAccount"],
        route["model"],
        at,
        "fixture:#{cycle_id}:#{key}"
      ]
    )
  end

  test "confirmed dead login switches from the migrated shared slot without fencing its successor",
       %{db: db} do
    assert {:ok, :ok} =
             ProviderAccounts.record_existing_shared(
               db,
               "fixture-host",
               :openai,
               :codex,
               :subscription,
               "signed_in",
               "ok",
               1
             )

    %{"id" => first, "signedInAt" => epoch} =
      ProviderAccounts.for_slot(db, "fixture-host", "codex", "shared")

    second = account(db, "Second")
    :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("codex"), "on")
    assert :switched = HarnessHealth.confirm_account_login_unusable(db, first, epoch)

    assert %{"loginState" => "needs_sign_in", "loginReason" => "rejected_by_provider"} =
             ProviderAccounts.get(db, first)

    assert %{"accountId" => ^second, "reason" => "login_unusable", "revision" => 2} =
             ProviderAccounts.serving(db, "codex", "fixture-host")

    assert {:ok, [[^first, ^epoch]]} =
             DB.query(db, "SELECT accountId,signedInAt FROM account_login_failures")

    assert_no_fence(db)
    assert :unchanged = HarnessHealth.confirm_account_login_unusable(db, first, epoch)
    assert %{"loginState" => "signed_in"} = ProviderAccounts.get(db, second)
  end

  test "a delayed rejection cannot invalidate credentials installed in a newer sign-in", %{db: db} do
    id = account(db, "First")
    old_epoch = ProviderAccounts.get(db, id)["signedInAt"]

    assert {:ok, :ok} =
             ProviderAccounts.mark_signed_in(db, id, %{"identityReason" => "not_checked"})

    assert ProviderAccounts.get(db, id)["signedInAt"] > old_epoch
    assert :unchanged = HarnessHealth.confirm_account_login_unusable(db, id, old_epoch)
    assert %{"loginState" => "signed_in"} = ProviderAccounts.get(db, id)
    assert {:ok, []} = DB.query(db, "SELECT accountId FROM account_login_failures")
  end

  @tag :tmp_dir
  test "account login confirmation uses an authenticated rejection from the owning slot", %{
    db: db,
    tmp_dir: base
  } do
    alias Tightbeam.{Credentials, Homes, Placement}

    host = Placement.local_host_name()

    {:ok, %{"id" => id, "slot" => slot}} =
      ProviderAccounts.onboarding_target(db, host, "openai", "codex", "new", "Probe")

    assert {:ok, :ok} =
             ProviderAccounts.mark_signed_in(db, id, %{"identityReason" => "not_checked"})

    account = ProviderAccounts.get(db, id)
    home = Homes.home_path(base, host, :codex, slot)
    File.mkdir_p!(home)
    path = Path.join(home, "auth.json")
    File.write!(path, "{}")

    for {response, rejected?} <- [
          {{:ok, %{status: 401}}, true},
          {{:ok, %{status: 403}}, false},
          {{:ok, %{status: 200}}, false},
          {{:error, :timeout}, false}
        ] do
      config = %{
        base_dir: base,
        db: db,
        account_credential_transport: fn target, request ->
          assert target.host_name == host
          assert List.last(request.command) == path
          response
        end
      }

      assert Credentials.account_login_rejected?(config, account) == rejected?
      assert %{"loginState" => "signed_in"} = ProviderAccounts.get(db, id)
    end
  end

  for harness <- ~w(claude codex) do
    test "#{harness} replays only confirmed pre-inference auth failures", %{
      db: db
    } do
      harness = unquote(harness)
      first = account(db, "First", harness)
      other = account(db, "Other", harness)
      assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)
      :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key(harness), "on")

      for {key, stage, confirmed?} <- [
            {"unconfirmed", :session, false},
            {"after-prompt", :prompt, true}
          ] do
        {_seq, _message} = enqueue_turn(db, key, false, harness)
        {:ok, turn} = Ledger.claim_next(db, key, "fixture-lane", true)
        fail_auth_turn(db, key, turn, stage, confirmed?)
      end

      assert %{"accountId" => ^first} = ProviderAccounts.serving(db, harness, "fixture-host")
      assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM health_redelivery_attempts")

      missed =
        for key <- ["first-auth", "late-auth"] do
          {_, message} = enqueue_turn(db, key, false, harness)
          {:ok, turn} = Ledger.claim_next(db, key, "fixture-lane", true)
          assert turn.account_signed_in_at == ProviderAccounts.get(db, first)["signedInAt"]
          {key, turn, message}
        end

      Enum.each(missed, fn {key, turn, _message} ->
        fail_auth_turn(db, key, turn, :session, true)
      end)

      assert_no_fence(db)

      assert %{"accountId" => ^other, "revision" => 2} =
               ProviderAccounts.serving(db, harness, "fixture-host")

      assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM account_login_failures")

      for {key, turn, message} <- missed do
        assert {:ok, 0} = DB.transaction(db, &Wakes.redeliver_account_switch_in_txn(&1, turn.seq))

        assert {:ok, %{account_id: ^other, message_id: ^message} = replay} =
                 Ledger.claim_next(db, key, "fixture-lane", true)

        deliver_turn(db, key, replay, System.system_time(:millisecond))
        assert :none = Ledger.claim_next(db, key, "fixture-lane", true)

        assert {:ok, [[^first, "failed"], [^other, "delivered"]]} =
                 DB.query(db, "SELECT accountId,status FROM turns WHERE messageId=?1 ORDER BY seq", [
                   message
                 ])
      end
    end
  end

  test "a callback before terminal commit leaves the exact confirmed source eligible for replay",
       %{
         db: db
       } do
    first = account(db, "First")
    other = account(db, "Other")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)
    :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("codex"), "on")
    {_seq, message} = enqueue_turn(db, "callback")
    {:ok, turn} = Ledger.claim_next(db, "callback", "fixture-lane", true)

    assert :switched =
             HarnessHealth.confirm_account_login_unusable(db, first, turn.account_signed_in_at)

    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM health_redelivery_attempts")
    fail_auth_turn(db, "callback", turn, :checkout, true)

    assert {:ok, %{account_id: ^other, message_id: ^message}} =
             Ledger.claim_next(db, "callback", "fixture-lane", true)
  end

  test "a confirmed result from an older claim cannot invalidate or replay after sign-in", %{
    db: db
  } do
    first = account(db, "First")
    _other = account(db, "Other")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)
    :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("codex"), "on")
    {_seq, _message} = enqueue_turn(db, "new-sign-in")
    {:ok, turn} = Ledger.claim_next(db, "new-sign-in", "fixture-lane", true)

    assert {:ok, :ok} =
             ProviderAccounts.mark_signed_in(db, first, %{"identityReason" => "not_checked"})

    fail_auth_turn(db, "new-sign-in", turn, :session, true)
    assert %{"loginState" => "signed_in"} = ProviderAccounts.get(db, first)
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM health_redelivery_attempts")
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM account_login_failures")
  end

  test "an account probe releases an auth incident and its confirmed pre-inference source", %{
    db: db
  } do
    ensure_main_session(db, "fixture")
    first = account(db, "First")
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first, 0)
    :ok = Org.put_setting(db, Tightbeam.AccountSelectionReads.setting_key("codex"), "on")
    {_seq, message} = enqueue_turn(db, "fenced-auth")
    {:ok, turn} = Ledger.claim_next(db, "fenced-auth", "fixture-lane", true)
    fail_auth_turn(db, "fenced-auth", turn, :session, true)

    assert {:ok, [["auth-dead", "open"]]} =
             DB.query(db, "SELECT failureClass,state FROM harness_health_incidents")

    replacement = account(db, "Replacement")

    assert {:ok, [probe]} =
             DB.transaction(
               db,
               &FenceProbe.claim_due_in_txn(&1, System.system_time(:millisecond))
             )

    assert probe.route["accountId"] == replacement

    assert {:ok, {:released, correlation}} =
             DB.transaction(
               db,
               &FenceProbe.finish_in_txn(&1, probe, :succeeded, System.system_time(:millisecond))
             )

    assert :ok = Wakes.redeliver_cycle_release(db, correlation, "codex", "fixture-host")

    assert {:ok, %{account_id: ^replacement, message_id: ^message}} =
             Ledger.claim_next(db, "fenced-auth", "fixture-lane", true)

    assert %{"loginState" => "needs_sign_in"} = ProviderAccounts.get(db, first)
  end

  defp fail_auth_turn(db, key, turn, stage, confirmed?) do
    session = Org.get(db, key)

    assert {:ok, _publication} =
             DB.transaction(db, fn txn ->
               assert Ledger.finish_in_txn(txn, turn.seq, "failed", "authorization rejected",
                        owner_lease: turn.owner_lease
                      )

               HarnessHealth.observe_turn_failure_in_txn(
                 txn,
                 session,
                 Map.put(turn, :session_key, key),
                 stage,
                 %{"status" => 401},
                 provider_accounts_enabled: true,
                 confirmed_account_auth: confirmed?
               )
             end)
  end

  defp deliver_turn(db, session_key, claimed, started_at) do
    session = Org.get(db, session_key)
    turn = Map.put(claimed, :session_key, session_key)

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               DB.Txn.q(txn, "UPDATE turns SET startedAt=?2 WHERE seq=?1", [turn.seq, started_at])

               assert Ledger.finish_in_txn(txn, turn.seq, "delivered", nil,
                        owner_lease: turn.owner_lease
                      )

               HarnessHealth.resolve_normal_turn_in_txn(txn, session, turn,
                 provider_accounts_enabled: true
               )
             end)
  end

  defp enqueue_turn(db, session_key, wake? \\ false, harness \\ "codex") do
    provider = if harness == "claude", do: "anthropic", else: "openai"

    {:ok, []} =
      DB.query(
        db,
        """
        INSERT INTO sessions
          (sessionKey, displayName, ownerUserId, origin, archetype, identityName, harness,
           provider, model, thinkingLevel, host, createdAt, updatedAt)
        VALUES (?1, 'Fixture', 'fixture', 'user:fixture', 'default', 'default', ?2,
                ?3, 'fixture-model', 'medium', 'fixture-host', 1, 1)
        """,
        [session_key, harness, provider]
      )

    wake_id =
      if wake? do
        Wakes.schedule(db, %{
          session_key: session_key,
          origin: "user:fixture",
          prompt: "original prompt",
          due_at: System.system_time(:millisecond)
        }).wake_id
      end

    {:appended, message} =
      Tightbeam.Projection.append(db, %{
        session_key: session_key,
        role: "user",
        content: "original prompt",
        sender: "user:fixture"
      })

    {:ok, original} =
      Ledger.enqueue(db, %{
        session_key: session_key,
        message_id: message.id,
        wake_id: wake_id,
        origin: "user:fixture",
        prompt: "original prompt"
      })

    {original, message.id}
  end

  defp assert_no_fence(db) do
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM harness_health_incidents")
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM harness_park_fences")
  end

  defp fail_turn(db, session_key, claimed) do
    session = Org.get(db, session_key)
    turn = Map.put(claimed, :session_key, session_key)

    limit =
      case session.harness do
        "claude" ->
          %{
            "data" => %{"errorKind" => "rate_limit"},
            "message" => "You've hit your weekly limit."
          }

        "codex" ->
          %{"data" => %{"codexErrorInfo" => "usageLimitExceeded"}}
      end

    assert {:ok, _} =
             DB.transaction(db, fn txn ->
               assert Ledger.finish_in_txn(txn, turn.seq, "failed", "provider usage limit",
                        owner_lease: turn.owner_lease
                      )

               Wakes.preserve_failed_intent_for_terminal_in_txn(txn, turn.seq)

               HarnessHealth.observe_turn_failure_in_txn(
                 txn,
                 session,
                 turn,
                 :prompt,
                 limit,
                 provider_accounts_enabled: true
               )
             end)
  end

  defp account(db, label, harness \\ "codex") do
    provider = if harness == "claude", do: "anthropic", else: "openai"

    {:ok, row} =
      ProviderAccounts.onboarding_target(db, "fixture-host", provider, harness, "new", label)

    id = row["id"]
    {:ok, :ok} = ProviderAccounts.mark_signed_in(db, id, %{"identityReason" => "not_checked"})
    id
  end

  defp window(db, id, window, scope, used, reset, at) do
    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO capacity_windows
                 (accountId, windowId, windowScope, usedPercent, resetAt, observedAt, readAttemptAt, freshness)
               VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?6, 'current')
               """,
               [id, window, scope, used, reset, at]
             )
  end

  defp choose(db, current, now) do
    {:ok, id} =
      DB.transaction(db, &Tightbeam.AccountSelectionReads.next_in_txn(&1, "codex", "fixture-host", current, now))

    id
  end
end
