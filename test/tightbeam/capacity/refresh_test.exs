defmodule Tightbeam.Capacity.RefreshTest do
  use ExUnit.Case, async: true

  alias Tightbeam.Capacity.{Observation, Refresh}

  @account "acct_one"
  @now 1_800_000_000_000

  test "concurrent wait and background reads share one collection" do
    test = self()
    supervisor = start_supervised!(Task.Supervisor)
    sample = %{observed_at: @now - 60_000}

    refresh =
      start_supervised!(
        {Refresh,
         task_supervisor: supervisor,
         now: fn -> @now end,
         entry: fn _ ->
           send(test, :entry_read)
           %{Observation.empty() | sample: sample}
         end,
         collect: fn id, started ->
           send(test, {:started, self(), id, started})

           receive do
             :finish -> {:ok, %{Observation.empty() | sample: %{observed_at: @now}}}
           end
         end}
      )

    assert %{status: "stale", sample: ^sample} = Refresh.read(refresh, @account, :background)
    assert_receive {:started, worker, @account, @now}
    assert_receive :entry_read
    assert %{status: "stale", sample: ^sample} = Refresh.read(refresh, @account, :background)
    assert_receive :entry_read
    wait = Task.async(fn -> Refresh.read(refresh, @account, :wait) end)
    assert_receive :entry_read
    refute_receive {:started, _, _, _}

    send(worker, :finish)
    assert %{status: "live", sample: %{observed_at: @now}} = Task.await(wait)
  end

  test "a profile hold saves usage and suppresses the next forced collection" do
    supervisor = start_supervised!(Task.Supervisor)

    sample = %{
      observed_at: @now,
      plan: "max",
      windows: [%{id: "five_hour", used_percent: 42}],
      profile_hold: %{code: "UPSTREAM_RATE_LIMITED", retry_after_seconds: 3600}
    }

    entry = Observation.record(Observation.empty(), {:ok, sample}, @now - 10, @now)

    assert entry.retry_at == @now + :timer.hours(1)
    refute Map.has_key?(entry.sample, :profile_hold)

    refresh =
      start_supervised!(
        {Refresh,
         task_supervisor: supervisor,
         now: fn -> @now + 1 end,
         entry: fn _ -> entry end,
         collect: fn _, _ -> flunk("profile hold must suppress provider work") end}
      )

    assert %{status: "cache", sample: %{windows: [%{used_percent: 42}]}, error: nil} =
             Refresh.read(refresh, @account, :wait)
  end

  test "tracking accounts arms one due refresh and respects a future hold" do
    test = self()
    supervisor = start_supervised!(Task.Supervisor)
    held = "acct_held"

    refresh =
      start_supervised!(
        {Refresh,
         task_supervisor: supervisor,
         now: fn -> @now end,
         entry: fn
           ^held -> %{Observation.empty() | retry_at: @now + 60_000}
           _ -> Observation.empty()
         end,
         collect: fn id, at ->
           send(test, {:scheduled, id})
           {:ok, %{Observation.empty() | attempted_at: at}}
         end}
      )

    Refresh.track(refresh, [held, @account])
    assert_receive {:scheduled, @account}
    refute_receive {:scheduled, _}
  end

  test "a sign-in schedules the exact account and coalesces events during its read" do
    test = self()
    supervisor = start_supervised!(Task.Supervisor)
    entry = %{Observation.empty() | attempted_at: @now}

    refresh =
      start_supervised!(
        {Refresh,
         task_supervisor: supervisor,
         now: fn -> @now end,
         entry: fn _ -> entry end,
         collect: fn id, _ ->
           send(test, {:collecting, id, self()})

           receive do
             :finish -> {:ok, entry}
           end
         end}
      )

    Refresh.track(refresh, ["acct_other"])
    Refresh.account_changed(refresh, @account, :signed_in)
    assert_receive {:collecting, @account, first}

    Refresh.account_changed(refresh, @account, :resigned_same_identity)
    Refresh.account_changed(refresh, @account, :limit_observed)
    :sys.get_state(refresh)
    refute_receive {:collecting, _, _}

    send(first, :finish)
    assert_receive {:collecting, @account, second}
    assert second != first
    send(second, :finish)
    refute_receive {:collecting, _, _}
  end

  test "a lifecycle event respects a hold and removal clears its scheduled retry" do
    test = self()
    supervisor = start_supervised!(Task.Supervisor)
    retry_at = @now + 60_000
    entry = %{Observation.empty() | attempted_at: @now, retry_at: retry_at}

    refresh =
      start_supervised!(
        {Refresh,
         task_supervisor: supervisor,
         now: fn -> @now end,
         entry: fn id ->
           send(test, {:checked_hold, id})
           entry
         end,
         collect: fn _, _ -> flunk("provider hold must suppress lifecycle reads") end}
      )

    Refresh.account_changed(refresh, @account, :limit_observed)
    assert_receive {:checked_hold, @account}
    assert %{due_by_account: %{@account => ^retry_at}} = :sys.get_state(refresh)

    Refresh.account_changed(refresh, @account, :removed)
    assert %{due_by_account: %{}, timer: nil} = :sys.get_state(refresh)
  end

  test "forced read under a rate-limit hold retains the previous observation" do
    supervisor = start_supervised!(Task.Supervisor)
    sample = %{observed_at: @now - 60_000}
    error = %{code: "UPSTREAM_RATE_LIMITED"}
    entry = %{Observation.empty() | sample: sample, error: error, retry_at: @now + 60_000}

    refresh =
      start_supervised!(
        {Refresh,
         task_supervisor: supervisor,
         now: fn -> @now end,
         entry: fn _ -> entry end,
         collect: fn _, _ -> flunk("rate-limited read must never invoke a probe") end}
      )

    assert %{status: "stale", sample: ^sample, error: ^error} =
             Refresh.read(refresh, @account, :wait)
  end
end
