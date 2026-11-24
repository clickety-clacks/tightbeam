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

  setup do
    db = start_supervised!({DB, path: ":memory:", name: :account_selection_fixture})
    :ok = Schema.ensure_all(db)
    %{db: db, now: 2_000_000}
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
    assert :ok = Tightbeam.Org.put_setting(db, AccountSelection.setting_key("codex"), "on")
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
    :ok = Org.put_setting(db, AccountSelection.setting_key("codex"), "on")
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
    :ok = Org.put_setting(db, AccountSelection.setting_key("codex"), "on")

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

  test "a success clears only its own account's limit and only if claimed after proof", %{db: db} do
    first = account(db, "First")
    second = account(db, "Second")
    :ok = Org.put_setting(db, AccountSelection.setting_key("codex"), "on")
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

    for {session_key, turn, started_at} <- [
          {"other-account", other, observed_at + 1},
          {"older", older, observed_at - 1}
        ] do
      deliver_turn(db, session_key, turn, started_at)
      assert [%{"clearedAt" => nil}] = ProviderAccounts.limits(db, first)
      assert {:ok, [["open"]]} = DB.query(db, "SELECT state FROM harness_health_incidents")
    end

    :ok = Tightbeam.HarnessProcess.complete_park(db, {:codex, "shared", "fixture-host"})
    {_seq, _message} = enqueue_turn(db, "after-proof")
    {:ok, later} = Ledger.claim_next(db, "after-proof", "fixture-lane", true)
    deliver_turn(db, "after-proof", later, observed_at + 1)
    assert [%{"clearCause" => "turn_succeeded"}] = ProviderAccounts.limits(db, first)
    assert {:ok, [["resolved"]]} = DB.query(db, "SELECT state FROM harness_health_incidents")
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

  defp enqueue_turn(db, session_key, wake? \\ false) do
    {:ok, []} =
      DB.query(
        db,
        """
        INSERT INTO sessions
          (sessionKey, displayName, ownerUserId, origin, archetype, identityName, harness,
           provider, model, thinkingLevel, host, createdAt, updatedAt)
        VALUES (?1, 'Fixture', 'fixture', 'user:fixture', 'default', 'default', 'codex',
                'openai', 'fixture-model', 'medium', 'fixture-host', 1, 1)
        """,
        [session_key]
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
                 %{"data" => %{"codexErrorInfo" => "usageLimitExceeded"}},
                 provider_accounts_enabled: true
               )
             end)
  end

  defp account(db, label) do
    {:ok, row} =
      ProviderAccounts.onboarding_target(db, "fixture-host", "openai", "codex", "new", label)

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
      DB.transaction(db, &AccountSelection.next_in_txn(&1, "codex", "fixture-host", current, now))

    id
  end
end
