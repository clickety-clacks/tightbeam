defmodule Tightbeam.AccountSelectionTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{AccountSelection, DB, ProviderAccounts, Schema}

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
