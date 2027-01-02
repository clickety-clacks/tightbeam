defmodule Tightbeam.HarnessHealth.RecoverySchedule do
  @moduledoc false
  require Logger

  alias Tightbeam.{AccountSelection, DB, Id, Rules}
  alias Tightbeam.DB.Txn
  alias Tightbeam.HarnessHealth.RecoveryScheduler
  alias Tightbeam.RowReactions.Snapshot

  @family "harness-health-recovery"
  @slot "cycle"
  @settings ~w(eligible_failure_classes interval_ms timeout_ms start withdraw reschedule release)
  @reactions %{
    "start" => "schedule_one_cycle_for_eligible_open_hold",
    "withdraw" => "withdraw_resolved_or_ineligible_cycle_at_delivery",
    "reschedule" => "move_the_single_pending_cycle_in_place",
    "release" => "resolve_only_after_all_constituent_routes_succeed"
  }
  @classes ~w(auth-dead rate-limit-dead adapter_unavailable model_unavailable task_crash interrupted-outcome-unknown)
  @migration "harness-health-recovery-schedules/v1"
  @max_backoff_ms 3_600_000
  @requested_accounts """
  SELECT 1 FROM account_recovery_due due
  JOIN provider_accounts account ON account.id=due.accountId
  WHERE account.harness=incident.harness AND account.host=incident.host
    AND (account.slot='shared' OR EXISTS (
      SELECT 1 FROM account_route_parks park
      WHERE park.adapterKey=incident.harness || ':shared@' || incident.host
    ))
  """
  @unchecked_accounts @requested_accounts <>
                        """
                        AND account.enabled=1 AND account.loginState='signed_in'
                        AND (account.kind='subscription' OR (account.kind='api_key' AND account.slot='shared'))
                          AND NOT EXISTS (
                            SELECT 1 FROM harness_health_recovery_checks check_row
                            WHERE check_row.holdId=schedule.holdId AND check_row.cycleId=schedule.cycleId
                              AND json_extract(check_row.routeJson,'$.accountId')=account.id
                              AND json_extract(check_row.routeJson,'$.accountVersion')=account.rowVersion
                              AND json_extract(check_row.routeJson,'$.servingRevision')=COALESCE((
                                SELECT serving.revision FROM account_serving serving
                                WHERE serving.harness=account.harness AND serving.host=account.host
                              ),0)
                          )
                        """

  @ddl """
  CREATE TABLE harness_health_recovery_schedules (
    holdId TEXT PRIMARY KEY REFERENCES harness_health_incidents(id),
    org TEXT NOT NULL,
    family TEXT NOT NULL,
    slot TEXT NOT NULL,
    sourceEventId TEXT NOT NULL,
    cycleId TEXT NOT NULL UNIQUE,
    failureClass TEXT NOT NULL,
    eligibleClasses TEXT NOT NULL,
    intervalMs INTEGER NOT NULL CHECK(intervalMs > 0),
    timeoutMs INTEGER NOT NULL CHECK(timeoutMs > 0),
    policyDigest TEXT NOT NULL,
    dueAt INTEGER NOT NULL CHECK(dueAt >= 0),
    startedAt INTEGER,
    previousStartedAt INTEGER,
    status TEXT NOT NULL CHECK(status IN ('pending','due','withdrawn','completed')),
    createdAt INTEGER NOT NULL CHECK(createdAt >= 0),
    updatedAt INTEGER NOT NULL CHECK(updatedAt >= 0),
    UNIQUE(org,family,sourceEventId,slot)
  );
  CREATE INDEX harness_health_recovery_schedule_due
    ON harness_health_recovery_schedules(status,dueAt,holdId);
  """

  def ensure_schema(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1", [
                  @migration
                ]) do
             [[1]] ->
               validate_schema!(txn)

             [] ->
               :ok = Txn.exec(txn, @ddl)

               Txn.q(
                 txn,
                 "INSERT INTO supervision_liveness_migrations(migrationId,appliedAt,affectedRows,cause,principal) VALUES(?1,?2,0,'release_upgrade','process:tightbeam')",
                 [@migration, System.system_time(:millisecond)]
               )

               :ok
           end

           :ok
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  def reconcile_hold_in_txn(txn, hold, source_event_id, now, opts \\ []) do
    policy = policy()

    case policy do
      {:ok, settings, digest} ->
        reconcile_with_policy(txn, hold, source_event_id, settings, digest, now, opts)

      :unavailable ->
        withdraw(txn, hold["id"], now)
    end

    :ok
  end

  def reconcile_open_holds_in_txn(txn, now) do
    policy = policy()

    open_holds =
      Txn.q(
        txn,
        "SELECT id FROM harness_health_incidents WHERE state='open' ORDER BY openedAt,id"
      )
      |> Enum.map(fn [id] -> Snapshot.harness_health_hold(txn, id) end)

    open_ids = MapSet.new(Enum.map(open_holds, & &1["id"]))

    case policy do
      {:ok, settings, digest} ->
        Enum.each(open_holds, fn hold ->
          source_event_id = "harness-health-hold:#{hold["id"]}:opened"

          reconcile_with_policy(
            txn,
            hold,
            source_event_id,
            settings,
            digest,
            now,
            cutover: true
          )
        end)

      :unavailable ->
        Txn.q(
          txn,
          "UPDATE harness_health_recovery_schedules SET status='withdrawn',updatedAt=?1 WHERE status IN ('pending','due')",
          [now]
        )
    end

    Txn.q(
      txn,
      "SELECT holdId FROM harness_health_recovery_schedules WHERE status IN ('pending','due')"
    )
    |> Enum.each(fn [hold_id] ->
      unless MapSet.member?(open_ids, hold_id) do
        withdraw(txn, hold_id, now)
      end
    end)

    :ok
  end

  def reconcile_open_holds(db, now \\ System.system_time(:millisecond)) do
    case DB.transaction(db, &reconcile_open_holds_in_txn(&1, now)) do
      {:ok, :ok} ->
        RecoveryScheduler.refresh()
        :ok

      {:error, error} ->
        raise error
    end
  end

  @doc "Start the existing rate-limit recovery cycle now for an operator-requested retry."
  def retry_now(db, incident_id) when is_binary(incident_id) do
    now = System.system_time(:millisecond)

    result = DB.transaction(db, &retry_now_in_txn(&1, incident_id, now, :operator))

    case result do
      {:ok, {status, cycle_id}} when status in [:ok, :already_running] ->
        RecoveryScheduler.refresh()
        {status, cycle_id}

      {:ok, other} ->
        other

      {:error, error} ->
        {:error, inspect(error)}
    end
  end

  @doc false
  def retryable_hold_in_txn?(txn, incident_id) do
    with %{
           "state" => "open",
           "failureClass" => "rate-limit-dead",
           "routesComplete" => true,
           "routes" => [_ | _] = routes
         } = hold <- Snapshot.harness_health_hold(txn, incident_id),
         {:ok, settings, _digest} <- policy() do
      eligible?(hold, settings) and
        Enum.all?(routes, fn route ->
          Tightbeam.Harness.RecoveryProbe.supported_route?(route) and
            not is_nil(Tightbeam.Placement.host_in_txn(txn, "", route["host"]))
        end)
    else
      _ -> false
    end
  end

  @doc false
  def retry_now_in_txn(txn, incident_id, now, caller)
      when caller in [:operator, :coordinator, :account_outage, :sign_in_renewed] do
    case Snapshot.harness_health_hold(txn, incident_id) do
      %{
        "state" => "open",
        "failureClass" => "rate-limit-dead",
        "routesComplete" => true,
        "routes" => [_ | _]
      } = hold ->
        source = "harness-health-hold:#{incident_id}:opened"
        reconcile_hold_in_txn(txn, hold, source, now,
          explicit_retry: caller in [:operator, :sign_in_renewed]
        )

        case Txn.q(
               txn,
               "SELECT cycleId,status FROM harness_health_recovery_schedules WHERE holdId=?1",
               [incident_id]
             ) do
          [[cycle_id, status]] when status in ["pending", "due"] ->
            if Tightbeam.AccountSelectionReads.recovery_storage?(txn) and
                 (caller == :account_outage or
                    (caller == :operator and
                       Tightbeam.AccountSelectionReads.switching_enabled_in_txn?(
                         txn,
                         hold["harness"]
                       ) and
                       Tightbeam.AccountSelectionReads.scoped_recovery_in_txn?(txn, hold))) do
              AccountSelection.request_fenced_route_probes_in_txn(
                txn,
                hold["harness"],
                hold["host"],
                now
              )
            end

            if caller == :operator do
              mark_operator_retry_in_txn(txn, incident_id, cycle_id, now)
            end

            if status == "pending" do
              Txn.q(
                txn,
                "UPDATE harness_health_recovery_schedules SET dueAt=?2,updatedAt=?2 WHERE holdId=?1 AND cycleId=?3 AND status='pending'",
                [incident_id, now, cycle_id]
              )

              {:ok, cycle_id}
            else
              {:already_running, cycle_id}
            end

          _ ->
            {:error, "rate-limit recovery is not available for this incident"}
        end

      %{"state" => "open", "failureClass" => "rate-limit-dead"} ->
        {:error, "the affected harness routes are incomplete"}

      %{"state" => "open"} ->
        {:error, "only a usage-limit incident can be retried"}

      _ ->
        {:error, "no open incident has that ID"}
    end
  end

  defp mark_operator_retry_in_txn(txn, incident_id, cycle_id, now) do
    Txn.q(
      txn,
      "UPDATE harness_health_recovery_schedules SET sourceEventId=?3,updatedAt=?2 WHERE holdId=?1 AND cycleId=?4",
      [incident_id, now, "operator-retry:" <> cycle_id, cycle_id]
    )
  end

  @doc "Recheck open usage-limit holds after the harness credential changes."
  defdelegate credential_changed(db, provider, host), to: Tightbeam.Harness.RecoveryProbe

  @doc false
  def sign_in_renewed(db, %{"host" => host, "harness" => harness} = sign_in) do
    now = System.system_time(:millisecond)

    {:ok, restarted?} =
      DB.transaction(db, fn txn ->
        bound_restarted? =
          Txn.q(
            txn,
            "SELECT id FROM harness_health_incidents WHERE harness=?1 AND host=?2 AND state='open' AND failureClass='rate-limit-dead'",
            [harness, host]
          )
          |> Enum.map(fn [hold_id] ->
            if Tightbeam.HarnessHealth.RecoveryCheck.renew_compactor_routes_in_txn(
                 txn,
                 hold_id,
                 sign_in["id"]
               ) do
              match?({:ok, _}, retry_now_in_txn(txn, hold_id, now, :sign_in_renewed))
            else
              false
            end
          end)
          |> Enum.any?()

        Txn.q(
          txn,
          """
          SELECT schedule.holdId,schedule.cycleId FROM harness_health_recovery_schedules schedule
          JOIN harness_health_incidents hold ON hold.id=schedule.holdId
          WHERE hold.harness=?1 AND hold.host=?2 AND hold.state='open'
            AND hold.failureClass='rate-limit-dead' AND schedule.status='withdrawn'
          """,
          [harness, host]
        )
        |> Enum.map(fn [hold_id, cycle_id] ->
          if Tightbeam.HarnessHealth.RecoveryCheck.expired_login_renewed_in_txn?(
               txn,
               hold_id,
               cycle_id,
               sign_in
             ) do
            match?({:ok, _}, retry_now_in_txn(txn, hold_id, now, :sign_in_renewed))
          else
            false
          end
        end)
        |> Enum.any?()
        |> then(&(&1 or bound_restarted?))
      end)

    if restarted?, do: RecoveryScheduler.refresh()
    :ok
  end

  @doc false
  def operator_requested_in_txn?(_txn, _hold_id, nil), do: false

  def operator_requested_in_txn?(txn, hold_id, cycle_id) do
    Txn.q(
      txn,
      "SELECT 1 FROM harness_health_recovery_schedules WHERE holdId=?1 AND cycleId=?2 AND sourceEventId=?3",
      [hold_id, cycle_id, "operator-retry:" <> cycle_id]
    ) == [[1]]
  end

  def fire_due(db, now \\ System.system_time(:millisecond)) do
    case DB.transaction(db, &fire_due_in_txn(&1, now)) do
      {:ok, cycles} -> cycles
      {:error, error} -> raise error
    end
  end

  def fire_due_in_txn(txn, now) do
    due =
      Txn.q(
        txn,
        "SELECT holdId,cycleId FROM harness_health_recovery_schedules WHERE status='pending' AND dueAt<=?1 ORDER BY dueAt,holdId",
        [now]
      )

    Enum.flat_map(due, fn [hold_id, cycle_id] ->
      hold = Snapshot.harness_health_hold(txn, hold_id)

      case policy() do
        {:ok, settings, _digest} when not is_nil(hold) ->
          if eligible?(hold, settings) do
            Txn.q(
              txn,
              "UPDATE harness_health_recovery_schedules SET status='due',startedAt=?3,previousStartedAt=?3,updatedAt=?3 WHERE holdId=?1 AND cycleId=?2 AND status='pending'",
              [hold_id, cycle_id, now]
            )

            if Txn.changes(txn) == 1 do
              [%{"hold_id" => hold_id, "cycle_id" => cycle_id, "routes" => hold["routes"]}]
            else
              []
            end
          else
            withdraw(txn, hold_id, now)
            []
          end

        _ ->
          withdraw(txn, hold_id, now)
          []
      end
    end)
  end

  def next_due_at(db) do
    sql =
      if Tightbeam.AccountSelectionReads.recovery_storage?(db) do
        """
        SELECT MIN(schedule.dueAt)
        FROM harness_health_recovery_schedules schedule
        JOIN harness_health_incidents incident ON incident.id=schedule.holdId
        WHERE schedule.status='pending' OR (schedule.status='due' AND (
          EXISTS (#{@unchecked_accounts}) OR (
            EXISTS (#{@requested_accounts}) AND NOT EXISTS (
              SELECT 1 FROM harness_health_recovery_checks check_row
              WHERE check_row.holdId=schedule.holdId AND check_row.cycleId=schedule.cycleId
                AND check_row.outcome='running'
            )
          )
        ))
        """
      else
        "SELECT MIN(dueAt) FROM harness_health_recovery_schedules WHERE status='pending'"
      end

    case DB.query(db, sql) do
      {:ok, [[nil]]} ->
        nil

      {:ok, [[due_at]]} when is_integer(due_at) ->
        due_at

      {:ok, rows} ->
        raise ArgumentError, "invalid recovery schedule deadline rows: #{inspect(rows)}"

      {:error, error} ->
        raise error
    end
  end

  def unchecked_requested_accounts_in_txn?(txn, hold_id, cycle_id) do
    Tightbeam.AccountSelectionReads.recovery_storage?(txn) and
      Txn.q(
        txn,
        """
        SELECT 1 FROM harness_health_recovery_schedules schedule
        JOIN harness_health_incidents incident ON incident.id=schedule.holdId
        WHERE schedule.holdId=?1 AND schedule.cycleId=?2 AND schedule.status='due'
          AND EXISTS (#{@unchecked_accounts})
        """,
        [hold_id, cycle_id]
      ) == [[1]]
  end

  def probe_timeout_ms do
    case policy() do
      {:ok, settings, _digest} -> settings["timeout_ms"]
      _ -> 30_000
    end
  end

  def due_cycles(db) do
    case DB.query(
           db,
           "SELECT holdId,cycleId,sourceEventId,failureClass,eligibleClasses,intervalMs,timeoutMs,dueAt,startedAt FROM harness_health_recovery_schedules WHERE status='due' ORDER BY startedAt,holdId"
         ) do
      {:ok, rows} ->
        Enum.map(rows, fn [
                            hold_id,
                            cycle_id,
                            event_id,
                            failure_class,
                            classes,
                            interval,
                            timeout,
                            due,
                            started
                          ] ->
          %{
            "hold_id" => hold_id,
            "cycle_id" => cycle_id,
            "source_event_id" => event_id,
            "failure_class" => failure_class,
            "eligible_classes" => JSON.decode!(classes),
            "interval_ms" => interval,
            "timeout_ms" => timeout,
            "due_at" => due,
            "started_at" => started
          }
        end)

      {:error, error} ->
        raise error
    end
  end

  @doc false
  def finish_cycle_in_txn(txn, hold_id, cycle_id, now) do
    case Txn.q(
           txn,
           "SELECT sourceEventId,status FROM harness_health_recovery_schedules WHERE holdId=?1 AND cycleId=?2",
           [hold_id, cycle_id]
         ) do
      [[source_event_id, "due"]] ->
        Txn.q(
          txn,
          "UPDATE harness_health_recovery_schedules SET status='withdrawn',updatedAt=?3 WHERE holdId=?1 AND cycleId=?2 AND status='due'",
          [hold_id, cycle_id, now]
        )

        if Txn.changes(txn) == 1 do
          case Snapshot.harness_health_hold(txn, hold_id) do
            %{"state" => "open"} = hold ->
              reconcile_hold_in_txn(txn, hold, source_event_id, now)
              advance_account_probe_in_txn(txn, hold, now)

            _ ->
              :ok
          end
        else
          :ok
        end

      _ ->
        :ok
    end
  end

  defp advance_account_probe_in_txn(txn, %{"routesComplete" => true} = hold, now) do
    if Tightbeam.AccountSelectionReads.recovery_storage?(txn) do
      Txn.q(
        txn,
        """
        UPDATE harness_health_recovery_schedules SET dueAt=MIN(dueAt,?2)
        WHERE holdId=?1 AND status='pending' AND EXISTS (
          SELECT 1 FROM account_recovery_due due JOIN provider_accounts account ON account.id=due.accountId
          WHERE account.harness=?3 AND account.host=?4 AND account.enabled=1
            AND account.loginState='signed_in'
            AND (account.kind='subscription' OR (account.kind='api_key' AND account.slot='shared'))
        )
        """,
        [hold["id"], now, hold["harness"], hold["host"]]
      )
    end
  end

  defp advance_account_probe_in_txn(_txn, _hold, _now), do: :ok

  @doc false
  def complete_cycle_in_txn(txn, hold_id, cycle_id, now) do
    Txn.q(
      txn,
      "UPDATE harness_health_recovery_schedules SET status='completed',updatedAt=?3 WHERE holdId=?1 AND cycleId=?2 AND status IN ('due','withdrawn')",
      [hold_id, cycle_id, now]
    )

    if Txn.changes(txn) != 1, do: raise("harness health recovery cycle lost its release claim")
    :ok
  end

  @doc false
  def due_cycle_for_delivery_in_txn(txn, hold_id, cycle_id, now) do
    case Txn.q(
           txn,
           "SELECT startedAt,timeoutMs,status FROM harness_health_recovery_schedules WHERE holdId=?1 AND cycleId=?2",
           [hold_id, cycle_id]
         ) do
      [[started_at, timeout_ms, "due"]] ->
        hold = Snapshot.harness_health_hold(txn, hold_id)

        case {hold, policy()} do
          {%{"state" => "open"} = hold, {:ok, settings, _digest}} ->
            if eligible?(hold, settings) do
              {:ok, %{cycle_id: cycle_id, started_at: started_at, timeout_ms: timeout_ms}, hold}
            else
              finish_cycle_in_txn(txn, hold_id, cycle_id, now)
              :withdrawn
            end

          _ ->
            finish_cycle_in_txn(txn, hold_id, cycle_id, now)
            :withdrawn
        end

      _ ->
        :withdrawn
    end
  end

  defp reconcile_with_policy(txn, hold, source_event_id, settings, digest, now, opts) do
    if eligible?(hold, settings) and
         (opts[:explicit_retry] || not waiting_for_login?(txn, hold)) do
      upsert(txn, hold, source_event_id, settings, digest, now, opts)
    else
      withdraw(txn, hold["id"], now)
    end
  end

  defp waiting_for_login?(txn, hold) do
    case Txn.q(
           txn,
           "SELECT cycleId FROM harness_health_recovery_schedules WHERE holdId=?1 AND status='withdrawn'",
           [hold["id"]]
         ) do
      [[cycle_id]] ->
        Tightbeam.HarnessHealth.RecoveryCheck.expired_logins_in_txn?(txn, hold, cycle_id)

      [] ->
        false
    end
  end

  defp upsert(txn, hold, source_event_id, settings, digest, now, opts) do
    hold_id = hold["id"]
    interval_ms = settings["interval_ms"]

    case Txn.q(
           txn,
           "SELECT cycleId,status,policyDigest,intervalMs,previousStartedAt FROM harness_health_recovery_schedules WHERE holdId=?1",
           [hold_id]
         ) do
      [] ->
        due_at = initial_due_at(hold, settings, now, opts, nil)
        insert_cycle(txn, hold, source_event_id, settings, digest, due_at, now)

      [[cycle_id, "pending", ^digest, ^interval_ms, _previous_started_at]] ->
        Txn.q(
          txn,
          "UPDATE harness_health_recovery_schedules SET sourceEventId=?2,updatedAt=?3 WHERE holdId=?1 AND status='pending'",
          [hold_id, source_event_id, now]
        )

        cycle_id

      [[cycle_id, "pending", _old_digest, _old_interval, previous_started_at]] ->
        due_at =
          max(
            hold["openedAt"] + settings["interval_ms"],
            if(previous_started_at, do: previous_started_at + settings["interval_ms"], else: 0)
          )

        Txn.q(
          txn,
          "UPDATE harness_health_recovery_schedules SET sourceEventId=?2,eligibleClasses=?3,intervalMs=?4,timeoutMs=?5,policyDigest=?6,dueAt=?7,updatedAt=?8 WHERE holdId=?1 AND status='pending'",
          [
            hold_id,
            source_event_id,
            JSON.encode!(settings["eligible_failure_classes"]),
            settings["interval_ms"],
            settings["timeout_ms"],
            digest,
            due_at,
            now
          ]
        )

        cycle_id

      [[_cycle_id, "due", _old_digest, _old_interval, _previous_started_at]] ->
        :ok

      [[_cycle_id, "withdrawn", _old_digest, _old_interval, previous_started_at]] ->
        due_at = initial_due_at(hold, settings, now, opts, previous_started_at)
        insert_cycle(txn, hold, source_event_id, settings, digest, due_at, now, replace: true)
    end
  end

  defp insert_cycle(txn, hold, source_event_id, settings, digest, due_at, now, opts \\ []) do
    cycle_id = "hhrc_" <> Id.uuid4()
    hold_id = hold["id"]

    eligible_classes = JSON.encode!(settings["eligible_failure_classes"])

    if Keyword.get(opts, :replace, false) do
      Txn.q(
        txn,
        "UPDATE harness_health_recovery_schedules SET org=?2,family=?3,slot=?4,sourceEventId=?5,cycleId=?6,failureClass=?7,eligibleClasses=?8,intervalMs=?9,timeoutMs=?10,policyDigest=?11,dueAt=?12,startedAt=NULL,status='pending',updatedAt=?13 WHERE holdId=?1",
        [
          hold_id,
          hold["ownerUserId"] || "system",
          @family,
          @slot,
          source_event_id,
          cycle_id,
          hold["failureClass"],
          eligible_classes,
          settings["interval_ms"],
          settings["timeout_ms"],
          digest,
          due_at,
          now
        ]
      )
    else
      Txn.q(
        txn,
        "INSERT INTO harness_health_recovery_schedules(holdId,org,family,slot,sourceEventId,cycleId,failureClass,eligibleClasses,intervalMs,timeoutMs,policyDigest,dueAt,startedAt,previousStartedAt,status,createdAt,updatedAt) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,NULL,NULL,'pending',?13,?13)",
        [
          hold_id,
          hold["ownerUserId"] || "system",
          @family,
          @slot,
          source_event_id,
          cycle_id,
          hold["failureClass"],
          eligible_classes,
          settings["interval_ms"],
          settings["timeout_ms"],
          digest,
          due_at,
          now
        ]
      )
    end

    cycle_id
  end

  defp initial_due_at(hold, settings, now, opts, previous_started_at) do
    interval_ms =
      if previous_started_at,
        do:
          backoff_interval(
            max(previous_started_at - hold["openedAt"], 0),
            settings["interval_ms"]
          ),
        else: settings["interval_ms"]

    due_at =
      max(
        hold["openedAt"] + interval_ms,
        if(previous_started_at, do: previous_started_at + interval_ms, else: 0)
      )

    if Keyword.get(opts, :cutover, false), do: max(due_at, now), else: due_at
  end

  defp backoff_interval(_elapsed, interval) when interval >= @max_backoff_ms,
    do: @max_backoff_ms

  defp backoff_interval(elapsed, interval) when elapsed < interval, do: interval

  defp backoff_interval(elapsed, interval),
    do: backoff_interval(elapsed, min(interval * 2, @max_backoff_ms))

  defp withdraw(txn, hold_id, now) do
    Txn.q(
      txn,
      "UPDATE harness_health_recovery_schedules SET status='withdrawn',updatedAt=?2 WHERE holdId=?1 AND status IN ('pending','due')",
      [hold_id, now]
    )

    :ok
  end

  defp policy do
    case Rules.reaction_policy(@family) do
      %{settings: settings} when is_map(settings) ->
        if valid_settings?(settings) do
          digest =
            :crypto.hash(:sha256, JSON.encode!(settings))
            |> Base.encode16(case: :lower)

          {:ok, settings, digest}
        else
          Logger.warning("harness health recovery settings are invalid; no cycle selected")
          :unavailable
        end

      _ ->
        :unavailable
    end
  end

  defp valid_settings?(settings) do
    keys = settings |> Map.keys() |> Enum.sort()

    keys == Enum.sort(@settings) and
      is_list(settings["eligible_failure_classes"]) and
      Enum.all?(settings["eligible_failure_classes"], &(&1 in @classes)) and
      length(settings["eligible_failure_classes"]) ==
        length(Enum.uniq(settings["eligible_failure_classes"])) and
      is_integer(settings["interval_ms"]) and settings["interval_ms"] > 0 and
      is_integer(settings["timeout_ms"]) and settings["timeout_ms"] > 0 and
      Enum.all?(@reactions, fn {key, expected} -> settings[key] == expected end)
  end

  defp eligible?(%{"state" => "open", "failureClass" => failure_class}, settings),
    do: failure_class != "other" and failure_class in settings["eligible_failure_classes"]

  defp eligible?(_, _settings), do: false

  defp validate_schema!(txn) do
    columns =
      Txn.q(txn, "PRAGMA table_info(harness_health_recovery_schedules)")
      |> Enum.map(fn [_cid, name | _rest] -> name end)

    expected =
      ~w(holdId org family slot sourceEventId cycleId failureClass eligibleClasses intervalMs timeoutMs policyDigest dueAt startedAt previousStartedAt status createdAt updatedAt)

    unless columns == expected do
      raise ArgumentError, "incompatible harness health recovery schedule schema"
    end

    case Txn.q(
           txn,
           "SELECT 1 FROM sqlite_schema WHERE type='index' AND name='harness_health_recovery_schedule_due'"
         ) do
      [[1]] -> :ok
      _ -> raise ArgumentError, "harness health recovery schedule index is missing"
    end
  end
end

defmodule Tightbeam.HarnessHealth.RecoveryScheduler do
  @moduledoc false
  use GenServer

  alias Tightbeam.HarnessHealth.{FenceProbe, RecoverySchedule}

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def refresh(server \\ __MODULE__) do
    if GenServer.whereis(server), do: GenServer.cast(server, :refresh)
    :ok
  end

  @impl true
  def init(opts) do
    Tightbeam.DB.owed_work()

    db = Keyword.fetch!(opts, :db)
    base_dir = Keyword.get(opts, :base_dir)
    task_sup = Keyword.get(opts, :task_sup)
    :ok = Tightbeam.HarnessHealth.RecoveryCheck.ensure_schema(db)
    :ok = Tightbeam.HarnessHealth.RecoveryCheck.recover_running(db)
    :ok = FenceProbe.recover_running(db)
    :ok = RecoverySchedule.reconcile_open_holds(db)
    send(self(), :resume_due)
    {:ok, arm(%{db: db, base_dir: base_dir, task_sup: task_sup, timer: nil, token: nil})}
  end

  @impl true
  def handle_cast(:refresh, state), do: {:noreply, arm(state)}

  @impl true
  def handle_info(:resume_due, state) do
    resume_due(state, true)
    {:noreply, arm(state)}
  end

  @impl true
  def handle_info({:recovery_deadline, token}, %{token: token} = state) do
    resume_due(state, false)
    {:noreply, arm(%{state | timer: nil, token: nil})}
  end

  def handle_info({:recovery_deadline, _stale_token}, state), do: {:noreply, state}

  defp resume_due(%{base_dir: base_dir, task_sup: task_sup} = state, boot?)
       when is_binary(base_dir) and not is_nil(task_sup) do
    due_at = RecoverySchedule.next_due_at(state.db)

    if boot? or (is_integer(due_at) and due_at <= System.system_time(:millisecond)) do
      Tightbeam.HarnessHealth.RecoveryCheck.resume_due(state.db, base_dir, task_sup)
    end

    FenceProbe.start_due(state.db, base_dir, task_sup)
  end

  defp resume_due(_state, _boot?), do: :ok

  defp arm(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    token = make_ref()

    timer =
      case next_due_at(state) do
        nil ->
          nil

        due_at ->
          delay = min(max(due_at - System.system_time(:millisecond), 0), 2_147_483_647)
          Process.send_after(self(), {:recovery_deadline, token}, delay)
      end

    %{state | timer: timer, token: if(timer, do: token, else: nil)}
  end

  defp next_due_at(%{base_dir: base_dir, task_sup: task_sup, db: db})
       when is_binary(base_dir) and not is_nil(task_sup) do
    [RecoverySchedule.next_due_at(db), FenceProbe.next_due_at(db)]
    |> Enum.reject(&is_nil/1)
    |> Enum.min(fn -> nil end)
  end

  defp next_due_at(state), do: RecoverySchedule.next_due_at(state.db)
end
