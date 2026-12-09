defmodule Tightbeam.PacedResumeTest do
  @moduledoc """
  When a model account's limit lifts, the sessions parked on it resume
  gradually: the lane manager starts at most `adapter_load_soft_cap` of them per
  resume step, in the order their work queued, and every one of them resumes.

  Each release trigger that lifts the park is exercised: the provider's stated
  reset firing, and an operator's assignment repair lifting the park (which
  starts only the repaired session itself; the others wait for the lane
  manager, whose consistency pass must not start them in one burst).

  The scale is the December park (about 150 sessions on one account). The
  yardstick is the gateway's own overload signal: its database owner reports
  "database overloaded" when its queue reaches the overload limit, and a burst
  of that many lanes claiming at once crosses it.
  """
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, HarnessHealth, HarnessProcess, LaneManager, Ledger, Org, RateLimitReset}

  @key {:claude, "shared", "testhost"}
  @sessions 150
  # Shorter than the gateway's one-second step, so the run stays quick; a
  # faster pace that stays under the overload signal bounds the real one too.
  @step_ms 100

  setup do
    db = :"paced_resume_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    ensure_main_session(db, "tester")

    keys = for i <- 1..@sessions, do: "parked-#{String.pad_leading("#{i}", 3, "0")}"

    for key <- keys do
      Org.create(db, %{
        session_key: key,
        display_name: key,
        owner_user_id: "tester",
        origin: "user:tester",
        archetype: "coder",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Tightbeam.Model.new("claude-sonnet-5")
      })
    end

    %{db: db, keys: keys}
  end

  for trigger <- [:stated_reset, :operator_repair] do
    @tag timeout: 120_000
    test "sessions parked on a limited account resume gradually after #{trigger}, and all resume",
         %{db: db, keys: keys} do
      {started, log} =
        ExUnit.CaptureLog.with_log(fn -> park_and_lift(db, keys, unquote(trigger)) end)

      # The resume never looks like overload to the gateway itself.
      refute log =~ "database overloaded"
      refute log =~ "database has not answered"

      Enum.each(started, fn {_, _, runner} -> send(runner, :finish) end)
    end
  end

  # The provider's stated reset has passed: the wake scheduler fires it.
  defp lift(db, _manager, :stated_reset) do
    start_supervised!(
      {Tightbeam.Wakes,
       db: db,
       name: Tightbeam.WakeScheduler,
       deliver: fn _ -> :retry end,
       internal_consumers: %{"rate_limit_reset" => &RateLimitReset.release(db, &1)}}
    )

    :ok
  end

  # An operator restarts or resumes an assignment held by the rate limit: the
  # repair lifts the park for the whole route (gateway assignment repair).
  defp lift(db, manager, :operator_repair) do
    :ok = HarnessProcess.complete_park(db, @key)
    # The lane manager's consistency pass runs before any resume step could
    # have drained the backlog; it must leave the queued sessions to the queue.
    :ok = LaneManager.reconcile(manager)
  end

  defp park_and_lift(db, keys, trigger) do
    batch = Application.get_env(:tightbeam, :adapter_load_soft_cap, 3)
    assert @sessions > 2 * batch

    # The account hits its limit: the shared route parks with a stated reset.
    :ok = park_with_reset(db)
    assert HarnessProcess.parked?(db, @key)
    manager = start_lanes(db)

    # Work keeps arriving for every session while the account is parked; none starts.
    seqs =
      for key <- keys do
        seq = enqueue(db, key)
        :ok = LaneManager.ensure_lane(manager, key)
        [{lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, key)
        :sys.get_state(lane)
        assert {:ok, [["queued"]]} = DB.query(db, "SELECT status FROM turns WHERE seq=?1", [seq])
        seq
      end

    refute_received {:started, _, _, _}
    # The limit lifts.
    :ok = lift(db, manager, trigger)

    assert_receive {:started, seq, at, runner}, 5_000
    refute HarnessProcess.parked?(db, @key)
    # The lane manager's consistency pass must not start the paced backlog at once.
    :ok = LaneManager.reconcile(manager)

    started =
      for _ <- 2..@sessions, reduce: [{seq, at, runner}] do
        acc ->
          assert_receive {:started, seq, at, runner}, 5_000 + @sessions * @step_ms
          [{seq, at, runner} | acc]
      end

    # Every parked session resumed, each exactly once.
    assert Enum.sort(Enum.map(started, &elem(&1, 0))) == Enum.sort(seqs)

    assert {:ok, [[@sessions]]} =
             DB.query(db, "SELECT count(*) FROM turns WHERE status='running'")

    # Resumption is spread over time: the n-th start waits for its resume step.
    times = started |> Enum.map(&elem(&1, 1)) |> Enum.sort()
    t0 = hd(times)

    times
    |> Enum.with_index()
    |> Enum.each(fn {at, index} ->
      step = div(index, batch)

      assert at - t0 >= step * @step_ms - div(@step_ms, 2),
             "start #{index + 1} came #{at - t0}ms after the first; resume step #{step} " <>
               "is due #{step * @step_ms}ms after it"
    end)

    # Oldest waiting work resumes first.
    first_step = started |> Enum.sort_by(&elem(&1, 1)) |> Enum.take(batch)
    assert Enum.sort(Enum.map(first_step, &elem(&1, 0))) == Enum.take(Enum.sort(seqs), batch)

    started
  end

  defp start_lanes(db) do
    parent = self()
    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})
    task_sup = start_supervised!({Task.Supervisor, []})
    lane_sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    start_supervised!(
      {LaneManager,
       db: db,
       lane_sup: lane_sup,
       task_sup: task_sup,
       name: Tightbeam.LaneManager,
       resume_step_ms: @step_ms,
       runner: fn turn ->
         send(parent, {:started, turn.seq, System.monotonic_time(:millisecond), self()})

         receive do
           :finish -> {:ok, %{text: "done"}}
         end
       end}
    )
  end

  defp park_with_reset(db) do
    # The provider stated a reset that has since passed, so the scheduler
    # releases the park as soon as it boots.
    reason = "You've hit your weekly limit · resets Sep 21 at 11pm (America/Los_Angeles)"
    observed = DateTime.to_unix(~U[2025-09-20 10:00:00Z], :millisecond)

    {:ok, _} =
      DB.transaction(db, fn txn ->
        result =
          HarnessHealth.observe_in_txn(txn, %{
            correlation_id: "account-limit",
            harness: "claude",
            host: "testhost",
            failure_class: "rate-limit-dead",
            evidence_kind: "authoritative-provider",
            session_key: "parked-001",
            assignment_id: nil,
            observed_at: observed,
            cause: reason,
            principal: "process:test"
          })

        RateLimitReset.schedule_in_txn(
          txn,
          %{harness: :claude, host: "testhost", session_key: "parked-001"},
          result,
          Tightbeam.Harness.Claude.reset_deadline(
            %{
              "code" => -32_603,
              "data" => %{"errorKind" => "rate_limit"},
              "message" => reason
            },
            observed
          )
        )
      end)

    :ok
  end

  defp enqueue(db, key) do
    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: key,
        message_id: "message-#{System.unique_integer([:positive])}",
        origin: "user:tester",
        prompt: "queued work"
      })

    seq
  end
end
