defmodule Tightbeam.HarnessHealth.RecoveryCheck do
  @moduledoc false

  alias Tightbeam.{DB, EventLog, Harness, Org, Wakes}
  alias Tightbeam.DB.Txn
  alias Tightbeam.Harness.RecoveryProbe
  alias Tightbeam.HarnessHealth.{RecoverySchedule, RecoveryScheduler}

  @checks_ddl """
  CREATE TABLE IF NOT EXISTS harness_health_recovery_checks (
    holdId TEXT NOT NULL REFERENCES harness_health_incidents(id),
    cycleId TEXT NOT NULL,
    routeKey TEXT NOT NULL,
    routeJson TEXT NOT NULL,
    harness TEXT NOT NULL,
    host TEXT NOT NULL,
    sharedAccount TEXT NOT NULL,
    model TEXT NOT NULL,
    startedAt INTEGER NOT NULL CHECK(startedAt >= 0),
    finishedAt INTEGER,
    outcome TEXT NOT NULL CHECK(outcome IN ('running','succeeded','failed','inconclusive','uncheckable')),
    errorExcerpt TEXT,
    eventId TEXT NOT NULL UNIQUE,
    org TEXT NOT NULL,
    PRIMARY KEY(holdId,cycleId,routeKey),
    CHECK((outcome='running' AND finishedAt IS NULL) OR
          (outcome!='running' AND finishedAt IS NOT NULL)),
    CHECK(errorExcerpt IS NULL OR length(errorExcerpt) <= 512)
  );
  CREATE INDEX IF NOT EXISTS harness_health_recovery_check_cycle
    ON harness_health_recovery_checks(holdId,cycleId,outcome,routeKey);

  CREATE TABLE IF NOT EXISTS harness_health_recovery_warnings (
    holdId TEXT PRIMARY KEY REFERENCES harness_health_incidents(id),
    reason TEXT NOT NULL,
    eventId TEXT NOT NULL UNIQUE,
    createdAt INTEGER NOT NULL CHECK(createdAt >= 0)
  );
  """

  @checks_columns ~w(
    holdId cycleId routeKey routeJson harness host sharedAccount model startedAt finishedAt
    outcome errorExcerpt eventId org
  )
  @warnings_columns ~w(holdId reason eventId createdAt)
  @route_fields ~w(harness host sharedAccount model accountId accountVersion servingRevision)
  def ensure_schema(db) do
    case DB.transaction(db, fn txn ->
           Txn.exec(txn, @checks_ddl)
           validate_schema!(txn)
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  def start_cycle(db, base_dir, task_sup, hold_id, cycle_id) do
    now = System.system_time(:millisecond)

    case DB.transaction(db, fn txn ->
           case RecoverySchedule.due_cycle_for_delivery_in_txn(txn, hold_id, cycle_id, now) do
             {:ok, schedule, hold} ->
               routes = cycle_routes_in_txn(txn, hold, cycle_id)

               if routes != [] do
                 checks =
                   routes
                   |> Enum.sort_by(&route_key/1)
                   |> Enum.flat_map(fn route ->
                     case insert_running_in_txn(txn, schedule, hold, route) do
                       {:inserted, check} -> [check]
                       :already_recorded -> []
                     end
                   end)

                 result =
                   if checks == [],
                     do: finalize_cycle_in_txn(txn, hold_id, cycle_id, now),
                     else: :running

                 {checks, result}
               else
                 warn_uncheckable_in_txn(txn, hold_id, "constituent routes are incomplete", now)
                 RecoverySchedule.finish_cycle_in_txn(txn, hold_id, cycle_id, now)
                 {[], :finished}
               end

             :withdrawn ->
               {[], :withdrawn}
           end
         end) do
      {:ok, {checks, result}} ->
        Enum.each(checks, &start_check(task_sup, db, base_dir, &1))
        after_cycle_result(db, result)

      {:error, error} ->
        raise error
    end
  end

  def recover_running(db) do
    now = System.system_time(:millisecond)

    case DB.transaction(db, fn txn ->
           rows =
             Txn.q(
               txn,
               "SELECT holdId,cycleId,routeKey FROM harness_health_recovery_checks WHERE outcome='running' ORDER BY holdId,cycleId,routeKey"
             )

           cycles =
             rows
             |> Enum.map(fn [hold_id, cycle_id, _route_key] -> {hold_id, cycle_id} end)
             |> Enum.uniq()

           Enum.each(rows, fn [hold_id, cycle_id, route_key] ->
             record_result_in_txn(txn, hold_id, cycle_id, route_key, "inconclusive", nil, now)
           end)

           Enum.each(cycles, fn {hold_id, cycle_id} ->
             finalize_cycle_in_txn(txn, hold_id, cycle_id, now)
           end)

           :ok
         end) do
      {:ok, :ok} ->
        RecoveryScheduler.refresh()
        :ok

      {:error, error} ->
        raise error
    end
  end

  def resume_due(db, base_dir, task_sup) do
    Wakes.resume_cycle_release_redeliveries(db)
    RecoverySchedule.fire_due(db, System.system_time(:millisecond))

    RecoverySchedule.due_cycles(db)
    |> Enum.each(fn cycle ->
      start_cycle(db, base_dir, task_sup, cycle["hold_id"], cycle["cycle_id"])
    end)

    :ok
  end

  @doc false
  def route_key(route) do
    route
    |> Map.take(@route_fields)
    |> JSON.encode!()
  end

  defp insert_running_in_txn(txn, schedule, hold, route) do
    key = route_key(route)
    event_id = check_event_id(hold["id"], schedule.cycle_id, key)
    route_json = JSON.encode!(Map.take(route, @route_fields))

    Txn.q(
      txn,
      """
      INSERT OR IGNORE INTO harness_health_recovery_checks
        (holdId,cycleId,routeKey,routeJson,harness,host,sharedAccount,model,startedAt,
         finishedAt,outcome,errorExcerpt,eventId,org)
      VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,NULL,'running',NULL,?10,?11)
      """,
      [
        hold["id"],
        schedule.cycle_id,
        key,
        route_json,
        route["harness"],
        route["host"],
        route["sharedAccount"],
        route["model"],
        schedule.started_at,
        event_id,
        hold["ownerUserId"] || "system"
      ]
    )

    if Txn.changes(txn) == 1 do
      {:inserted,
       %{
         hold_id: hold["id"],
         cycle_id: schedule.cycle_id,
         route_key: key,
         route: Map.take(route, @route_fields),
         started_at: schedule.started_at,
         timeout_ms: schedule.timeout_ms,
         org: hold["ownerUserId"] || "system"
       }}
    else
      :already_recorded
    end
  end

  defp start_check(task_sup, db, base_dir, check) do
    case Task.Supervisor.start_child(task_sup, fn ->
           DB.owed_work()

           result =
             RecoveryProbe.run_route(
               base_dir,
               db,
               check.route,
               check.timeout_ms
             )

           record_result(db, check, result)
         end) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        record_result(db, check, {:inconclusive, RecoveryProbe.diagnostic(reason)})
    end
  end

  defp record_result(db, check, {outcome, excerpt}) do
    now = System.system_time(:millisecond)
    excerpt = RecoveryProbe.sanitize_excerpt(excerpt)

    case DB.transaction(db, fn txn ->
           record_result_in_txn(
             txn,
             check.hold_id,
             check.cycle_id,
             check.route_key,
             Atom.to_string(outcome),
             excerpt,
             now
           )
         end) do
      {:ok, result} ->
        after_cycle_result(db, result)

      {:error, error} ->
        raise error
    end
  end

  defp after_cycle_result(db, {:released, release}) do
    harness = Harness.parse!(release.harness).id()

    Tightbeam.AdapterCoordinator.release_recovered_circuit(
      Tightbeam.AdapterCoordinator,
      {harness, release.slot, release.host}
    )

    Wakes.redeliver_cycle_release(db, release.correlation, release.harness, release.host)

    after_cycle_result(db, :ok)
  end

  defp after_cycle_result(_db, _result) do
    RecoveryScheduler.refresh()
    :ok
  end

  @doc false
  @spec record_result_in_txn(
          Txn.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          integer()
        ) :: :ok | {:released, map()}
  def record_result_in_txn(txn, hold_id, cycle_id, route_key, outcome, excerpt, finished_at)
      when outcome in ["succeeded", "failed", "inconclusive", "uncheckable"] do
    case Txn.q(
           txn,
           "SELECT routeJson,startedAt,eventId,org,outcome FROM harness_health_recovery_checks WHERE holdId=?1 AND cycleId=?2 AND routeKey=?3",
           [hold_id, cycle_id, route_key]
         ) do
      [[route_json, started_at, event_id, org, "running"]] ->
        Txn.q(
          txn,
          "UPDATE harness_health_recovery_checks SET finishedAt=?4,outcome=?5,errorExcerpt=?6 WHERE holdId=?1 AND cycleId=?2 AND routeKey=?3 AND outcome='running'",
          [hold_id, cycle_id, route_key, finished_at, outcome, excerpt]
        )

        if Txn.changes(txn) == 1 do
          route = JSON.decode!(route_json)

          if account_id = route["accountId"] do
            Txn.q(
              txn,
              """
              DELETE FROM account_recovery_due WHERE accountId=?1 AND requestedAt<=?2
                AND EXISTS (
                  SELECT 1 FROM provider_accounts account
                  LEFT JOIN account_serving serving
                    ON serving.harness=account.harness AND serving.host=account.host
                  WHERE account.id=?1 AND account.rowVersion=?3
                    AND COALESCE(serving.revision,0)=?4
                )
              """,
              [account_id, started_at, route["accountVersion"], route["servingRevision"]]
            )
          end

          check = %{
            event_id: event_id,
            org: org,
            hold_id: hold_id,
            cycle_id: cycle_id,
            route: route,
            started_at: started_at,
            finished_at: finished_at,
            outcome: outcome,
            error_excerpt: excerpt
          }

          Tightbeam.RowReactions.remember_harness_health_recovery_check_in_txn(txn, check)

          if outcome == "uncheckable" do
            if recovery_by_reset?(route["harness"], excerpt) do
              Tightbeam.RateLimitReset.schedule_skipped_probe_in_txn(txn, route)
            else
              warn_uncheckable_in_txn(txn, hold_id, "route capability unavailable", finished_at)
            end
          end

          operator_retry? = RecoverySchedule.operator_requested_in_txn?(txn, hold_id, cycle_id)
          result = finalize_cycle_in_txn(txn, hold_id, cycle_id, finished_at)

          if operator_retry? and cycle_finished_in_txn?(txn, hold_id, cycle_id),
            do: notify_operator_retry_in_txn(txn, hold_id, cycle_id, org, result, finished_at)

          result
        else
          :ok
        end

      _ ->
        :ok
    end
  end

  defp cycle_finished_in_txn?(txn, hold_id, cycle_id) do
    Txn.q(
      txn,
      "SELECT 1 FROM harness_health_recovery_schedules WHERE holdId=?1 AND cycleId=?2 AND status='due'",
      [hold_id, cycle_id]
    ) == []
  end

  defp notify_operator_retry_in_txn(txn, hold_id, cycle_id, owner, result, at)
       when is_binary(owner) and owner != "system" do
    {account_label, account_join} =
      if Tightbeam.AccountSelectionReads.recovery_storage?(txn) do
        {
          "account.label",
          "LEFT JOIN provider_accounts account ON account.id=json_extract(check_row.routeJson,'$.accountId')"
        }
      else
        {"NULL", ""}
      end

    rows =
      Txn.q(
        txn,
        """
        SELECT check_row.harness,check_row.host,check_row.model,check_row.outcome,
               check_row.errorExcerpt,#{account_label}
        FROM harness_health_recovery_checks check_row
        #{account_join}
        WHERE check_row.holdId=?1 AND check_row.cycleId=?2 ORDER BY check_row.routeKey
        """,
        [hold_id, cycle_id]
      )

    details =
      Enum.map_join(rows, "\n", fn [harness, host, model, outcome, excerpt, account_label] ->
        label =
          if account_label,
            do: "#{harness} on #{host} (#{model}, account #{account_label})",
            else: "#{harness} on #{host} (#{model})"

        case {outcome, Tightbeam.HarnessHealth.classify_turn_failure(excerpt)} do
          {"succeeded", _} ->
            "#{label}: probe succeeded"

          {"failed", "rate-limit-dead"} ->
            "#{label}: still over limit; provider response: #{excerpt}"

          {"failed", "auth-dead"} ->
            "#{label}: credential refused; sign in again. Provider response: #{excerpt}"

          {"failed", _} ->
            "#{label}: probe failed; fence remains. Response: #{excerpt}"

          {other, _} ->
            "#{label}: probe #{other}; fence remains. Response: #{excerpt || "none"}"
        end
      end)

    summary =
      if match?({:released, _}, result),
        do:
          "The usage-limit fence was released; circuit recovery and parked-work redelivery are proceeding.",
        else: "The usage-limit fence remains in place."

    Wakes.schedule_in_txn(txn, %{
      wake_id: "w_harness_retry_" <> cycle_id,
      session_key: Org.personal_session_key(owner),
      origin: "process:tightbeam",
      prompt: "Usage-limit retry for incident #{hold_id} finished. #{summary}\n#{details}",
      due_at: at,
      target_gate: 1
    })
  end

  defp notify_operator_retry_in_txn(_txn, _hold_id, _cycle_id, _owner, _result, _at), do: :ok

  defp finalize_cycle_in_txn(txn, hold_id, cycle_id, now) do
    running =
      Txn.q(
        txn,
        "SELECT 1 FROM harness_health_recovery_checks WHERE holdId=?1 AND cycleId=?2 AND outcome='running' LIMIT 1",
        [hold_id, cycle_id]
      )

    if running == [] and
         not RecoverySchedule.unchecked_requested_accounts_in_txn?(txn, hold_id, cycle_id) do
      case RecoverySchedule.due_cycle_for_delivery_in_txn(txn, hold_id, cycle_id, now) do
        {:ok, _schedule, _hold} ->
          case Tightbeam.HarnessHealth.resolve_recovery_cycle_in_txn(txn, hold_id, cycle_id, now) do
            {:resolved, incident, correlation} ->
              RecoverySchedule.complete_cycle_in_txn(txn, hold_id, cycle_id, now)

              {:released,
               %{
                 correlation: correlation,
                 harness: incident.harness,
                 host: incident.host,
                 slot: Map.get(incident, :account_slot, "shared")
               }}

            _ ->
              RecoverySchedule.finish_cycle_in_txn(txn, hold_id, cycle_id, now)
              :ok
          end

        :withdrawn ->
          :ok
      end
    else
      :ok
    end
  end

  def cycle_routes_in_txn(
        txn,
        %{"routesComplete" => true, "routes" => [_ | _]} = hold,
        cycle_id
      ) do
    {bound, ordinary} = Enum.split_with(hold["routes"], &is_binary(&1["accountId"]))
    bound = Enum.map(bound, &bound_cycle_route_in_txn(txn, &1))

    expanded =
      if ordinary != [] and Tightbeam.AccountSelectionReads.scoped_recovery_in_txn?(txn, hold) do
        primary = hd(ordinary)
        route_parked? = route_parked?(txn, hold)

        switching? =
          Tightbeam.AccountSelectionReads.switching_enabled_in_txn?(txn, hold["harness"])

        retry_all? =
          switching? and RecoverySchedule.operator_requested_in_txn?(txn, hold["id"], cycle_id)

        Txn.q(
          txn,
          """
          SELECT account.id,account.slot,account.rowVersion,COALESCE(serving.revision,0)
          FROM provider_accounts account
          LEFT JOIN account_recovery_due due ON due.accountId=account.id
          LEFT JOIN account_serving serving
            ON serving.harness=account.harness AND serving.host=account.host
          WHERE account.harness=?1 AND account.host=?2 AND account.enabled=1
            AND account.loginState='signed_in'
            AND (?5=1 OR account.slot='shared')
            AND (account.kind='subscription' OR (
              account.kind='api_key' AND account.slot='shared' AND due.accountId IS NOT NULL
            ))
            AND (?5=0 OR ?3=1 OR due.accountId IS NOT NULL OR (
              (?4=1 OR account.id=serving.accountId) AND NOT EXISTS (
                SELECT 1 FROM account_recovery_due requested
                JOIN provider_accounts candidate ON candidate.id=requested.accountId
                WHERE candidate.harness=?1 AND candidate.host=?2 AND candidate.enabled=1
                  AND candidate.loginState='signed_in'
                  AND (?5=1 OR candidate.slot='shared')
                  AND (candidate.kind='subscription' OR (
                    candidate.kind='api_key' AND candidate.slot='shared'
                  ))
              )
            ))
          ORDER BY account.signedInAt,account.id
          """,
          [
            hold["harness"],
            hold["host"],
            if(retry_all?, do: 1, else: 0),
            if(switching?, do: 1, else: 0),
            if(route_parked?, do: 1, else: 0)
          ]
        )
        |> Enum.map(fn [id, slot, version, revision] ->
          %{
            "harness" => hold["harness"],
            "host" => hold["host"],
            "model" => primary["model"],
            "sharedAccount" => slot,
            "accountId" => id,
            "accountVersion" => version,
            "servingRevision" => revision
          }
        end)
      else
        ordinary
      end

    Enum.uniq(bound ++ expanded)
  end

  def cycle_routes_in_txn(_txn, _hold, _cycle_id), do: []

  # Refresh the serving generation at probe time without changing the failed
  # account, slot, login version or model. The result path rechecks this same
  # generation before clearing the due row or accepting a positive witness.
  defp bound_cycle_route_in_txn(txn, route) do
    case Txn.q(
           txn,
           """
           SELECT COALESCE(serving.revision,0)
           FROM provider_accounts account
           LEFT JOIN account_serving serving
             ON serving.harness=account.harness AND serving.host=account.host
           WHERE account.id=?1 AND account.harness=?2 AND account.host=?3
             AND account.slot=?4 AND account.rowVersion=?5
             AND account.enabled=1 AND account.loginState='signed_in'
             AND (account.kind='subscription' OR (account.kind='api_key' AND account.slot='shared'))
           """,
           [
             route["accountId"],
             route["harness"],
             route["host"],
             route["sharedAccount"],
             route["accountVersion"]
           ]
         ) do
      [[revision]] -> Map.put(route, "servingRevision", revision)
      [] -> route
    end
  end

  @doc false
  def wait_for_reset_in_txn?(txn, account_id) do
    case Txn.q(
           txn,
           """
           SELECT account.harness,check_row.outcome,check_row.errorExcerpt
           FROM provider_accounts account
           JOIN harness_health_incidents hold
             ON hold.harness=account.harness AND hold.host=account.host
             AND hold.state='open' AND hold.failureClass='rate-limit-dead'
           JOIN harness_health_recovery_checks check_row ON check_row.holdId=hold.id
           WHERE account.id=?1 AND check_row.sharedAccount=account.slot
             AND check_row.finishedAt IS NOT NULL
             AND (
               (json_extract(check_row.routeJson,'$.accountId')=account.id
                 AND json_extract(check_row.routeJson,'$.accountVersion')=account.rowVersion)
               OR (account.slot='shared' AND json_extract(check_row.routeJson,'$.accountId') IS NULL)
             )
           ORDER BY check_row.finishedAt DESC,check_row.routeKey LIMIT 1
           """,
           [account_id]
         ) do
      [[harness, "uncheckable", error]] -> recovery_by_reset?(harness, error)
      _ -> false
    end
  end

  defp recovery_by_reset?(harness, error) do
    module = Tightbeam.Harness.parse!(harness)
    function_exported?(module, :recovery_by_reset?, 1) and module.recovery_by_reset?(error)
  end

  @doc false
  def expired_logins_in_txn?(txn, hold, cycle_id) do
    eligible = cycle_routes_in_txn(txn, hold, nil)
    expired = expired_logins_for_cycle(txn, hold["id"], cycle_id)

    eligible != [] and Enum.all?(eligible, &(recovery_login(&1) in expired))
  end

  @doc false
  def expired_login_renewed_in_txn?(txn, hold_id, cycle_id, sign_in) do
    Enum.any?(expired_logins_for_cycle(txn, hold_id, cycle_id), fn route ->
      route["sharedAccount"] == sign_in["slot"] and
        (is_nil(route["accountId"]) or route["accountId"] == sign_in["id"])
    end)
  end

  defp expired_logins_for_cycle(txn, hold_id, cycle_id) do
    Txn.q(
      txn,
      """
      SELECT routeJson,errorExcerpt FROM harness_health_recovery_checks
      WHERE holdId=?1 AND cycleId=?2 AND outcome='failed'
      """,
      [hold_id, cycle_id]
    )
    |> Enum.flat_map(fn [encoded, error] ->
      route = JSON.decode!(encoded)
      module = Tightbeam.Harness.parse!(route["harness"])

      if function_exported?(module, :recovery_login_expired?, 1) and
           module.recovery_login_expired?(error),
         do: [recovery_login(route)],
         else: []
    end)
  end

  defp recovery_login(route),
    do: Map.take(route, ~w(harness host sharedAccount accountId accountVersion))

  def recovery_witness_in_txn(
        txn,
        %{"state" => "open", "routesComplete" => true} = hold,
        cycle_id
      ) do
    cond do
      hold["boundCompactionOnly"] == true and not route_parked?(txn, hold) ->
        current = cycle_routes_in_txn(txn, hold, cycle_id)

        if Enum.all?(current, &exact_bound_success_in_txn?(txn, hold["id"], cycle_id, &1)) and
             Tightbeam.HarnessRouteCustody.shared_settled_in_txn?(
               txn,
               hold["harness"],
               hold["host"]
             ) do
          :bound_compaction
        end

      Tightbeam.AccountSelectionReads.scoped_recovery_in_txn?(txn, hold) ->
        account_witness_in_txn(txn, hold, cycle_id)

      true ->
        if all_current_routes_succeeded?(txn, hold["id"], hold, cycle_id), do: :legacy
    end
  end

  def recovery_witness_in_txn(_txn, _hold, _cycle_id), do: nil

  defp exact_bound_success_in_txn?(txn, hold_id, cycle_id, route) do
    bound_route_current_in_txn?(txn, route) and
      Txn.q(
        txn,
        """
        SELECT 1 FROM harness_health_recovery_checks check_row
        WHERE holdId=?1 AND cycleId=?2 AND routeKey=?3 AND outcome='succeeded'
          AND NOT EXISTS (
            SELECT 1 FROM account_limits standing
            WHERE standing.accountId=?4 AND standing.scope='account'
              AND standing.lastObservedAt>=check_row.startedAt
          )
        """,
        [hold_id, cycle_id, route_key(route), route["accountId"]]
      ) == [[1]]
  end

  defp bound_route_current_in_txn?(txn, route) do
    Txn.q(
      txn,
      """
      SELECT 1 FROM provider_accounts account
      LEFT JOIN account_serving serving
        ON serving.harness=account.harness AND serving.host=account.host
      WHERE account.id=?1 AND account.harness=?2 AND account.host=?3 AND account.slot=?4
        AND account.rowVersion=?5 AND COALESCE(serving.revision,0)=?6
        AND account.enabled=1 AND account.loginState='signed_in'
        AND (account.kind='subscription' OR (account.kind='api_key' AND account.slot='shared'))
      """,
      [
        route["accountId"],
        route["harness"],
        route["host"],
        route["sharedAccount"],
        route["accountVersion"],
        route["servingRevision"]
      ]
    ) == [[1]]
  end

  @doc false
  def renew_compactor_routes_in_txn(txn, hold_id, account_id \\ nil) do
    hold = Tightbeam.RowReactions.Snapshot.harness_health_hold(txn, hold_id)

    renewed =
      if hold && hold["state"] == "open" do
        Txn.q(
          txn,
          """
          SELECT event.detail FROM lifecycle_events event
          JOIN harness_health_observations observation
            ON observation.id=json_extract(event.detail,'$.observationId')
           AND observation.incidentId=event.subject
          WHERE event.subject=?1 AND observation.correlationId LIKE 'switch-compaction:%'
            AND observation.evidenceKind='authoritative-provider'
            AND json_type(event.detail,'$.recoveryRoute')='object'
            AND event.id=(SELECT MAX(latest.id) FROM lifecycle_events latest
                          WHERE latest.subject=event.subject
                            AND json_extract(latest.detail,'$.observationId')=observation.id
                            AND json_type(latest.detail,'$.recoveryRoute')='object')
          """,
          [hold_id]
        )
        |> Enum.map(fn [encoded] ->
          detail = JSON.decode!(encoded)
          route = detail["recoveryRoute"]

          if is_binary(route["accountId"]) and
               (is_nil(account_id) or account_id == route["accountId"]) do
            case Txn.q(
                   txn,
                   """
                   SELECT account.rowVersion,COALESCE(serving.revision,0)
                   FROM provider_accounts account
                   LEFT JOIN account_serving serving
                     ON serving.harness=account.harness AND serving.host=account.host
                   WHERE account.id=?1 AND account.harness=?2 AND account.host=?3 AND account.slot=?4
                     AND account.enabled=1 AND account.loginState='signed_in'
                     AND (account.kind='subscription' OR (account.kind='api_key' AND account.slot='shared'))
                   """,
                   [route["accountId"], route["harness"], route["host"], route["sharedAccount"]]
                 ) do
              [[version, revision]] ->
                if version != route["accountVersion"] do
                  renewed =
                    route
                    |> Map.put("accountVersion", version)
                    |> Map.put("servingRevision", revision)

                  EventLog.lifecycle_in_txn(
                    txn,
                    "harness_health_recovery_route_renewed",
                    hold_id,
                    JSON.encode!(Map.put(detail, "recoveryRoute", renewed))
                  )

                  true
                else
                  false
                end

              _ ->
                false
            end
          else
            false
          end
        end)
      else
        []
      end

    Enum.any?(renewed)
  end

  defp account_witness_in_txn(txn, hold, cycle_id) do
    route_parked? = route_parked?(txn, hold)

    settled? =
      if route_parked?,
        do:
          Tightbeam.HarnessRouteCustody.route_settled_in_txn?(txn, hold["harness"], hold["host"]),
        else:
          Tightbeam.HarnessRouteCustody.shared_settled_in_txn?(txn, hold["harness"], hold["host"])

    if settled? do
      case Txn.q(
             txn,
             """
             SELECT account.id,account.slot FROM harness_health_recovery_checks check_row
             JOIN provider_accounts account ON account.id=json_extract(check_row.routeJson,'$.accountId')
             LEFT JOIN account_serving serving
               ON serving.harness=account.harness AND serving.host=account.host
             WHERE check_row.holdId=?1 AND check_row.cycleId=?2 AND check_row.outcome='succeeded'
               AND check_row.harness=?3 AND check_row.host=?4
               AND account.harness=?3 AND account.host=?4 AND account.slot=check_row.sharedAccount
               AND (?5=1 OR account.slot='shared')
               AND account.rowVersion=json_extract(check_row.routeJson,'$.accountVersion')
               AND COALESCE(serving.revision,0)=json_extract(check_row.routeJson,'$.servingRevision')
               AND account.enabled=1 AND account.loginState='signed_in'
               AND (account.kind='subscription' OR (account.kind='api_key' AND account.slot='shared'))
               AND NOT EXISTS (
                 SELECT 1 FROM account_limits standing
                 WHERE standing.accountId=account.id AND standing.scope='account'
                   AND standing.lastObservedAt>=check_row.startedAt
               )
             ORDER BY check_row.finishedAt,check_row.routeKey LIMIT 1
             """,
             [
               hold["id"],
               cycle_id,
               hold["harness"],
               hold["host"],
               if(route_parked?, do: 1, else: 0)
             ]
           ) do
        [[id, slot]] -> {:account, id, slot, route_parked?}
        [] -> nil
      end
    end
  end

  defp route_parked?(txn, hold) do
    Tightbeam.HarnessRouteCustody.route_parked_in_txn?(
      txn,
      {hold["harness"], "shared", hold["host"]}
    )
  end

  defp all_current_routes_succeeded?(
         txn,
         hold_id,
         %{"routesComplete" => true, "routes" => routes},
         cycle_id
       )
       when is_list(routes) and routes != [] do
    # A route whose model the account's catalog does not offer cannot be
    # checked, so it does not hold the lane for routes that succeeded.
    outcomes =
      Enum.map(routes, fn route ->
        case Txn.q(
               txn,
               "SELECT outcome,errorExcerpt FROM harness_health_recovery_checks WHERE holdId=?1 AND cycleId=?2 AND routeKey=?3",
               [hold_id, cycle_id, route_key(route)]
             ) do
          [["succeeded", _excerpt]] ->
            :succeeded

          [["uncheckable", excerpt]] ->
            if RecoveryProbe.model_not_offered?(excerpt),
              do: :model_not_offered,
              else: :blocking

          _ ->
            :blocking
        end
      end)

    :succeeded in outcomes and :blocking not in outcomes
  end

  defp all_current_routes_succeeded?(_txn, _hold_id, _hold, _cycle_id), do: false

  defp warn_uncheckable_in_txn(txn, hold_id, reason, at) do
    event_id = "harness-health-recovery-uncheckable:" <> hold_id

    Txn.q(
      txn,
      "INSERT OR IGNORE INTO harness_health_recovery_warnings(holdId,reason,eventId,createdAt) VALUES(?1,?2,?3,?4)",
      [hold_id, reason, event_id, at]
    )

    if Txn.changes(txn) == 1 do
      EventLog.lifecycle_in_txn(
        txn,
        "harness_health_recovery_uncheckable",
        hold_id,
        JSON.encode!(%{holdId: hold_id, reason: reason, eventId: event_id})
      )
    end

    :ok
  end

  defp check_event_id(hold_id, cycle_id, route_key) do
    digest =
      :crypto.hash(:sha256, JSON.encode!([hold_id, cycle_id, route_key]))
      |> Base.url_encode64(padding: false)

    "harness-health-recovery-check:" <> digest
  end

  defp validate_schema!(txn) do
    checks =
      Txn.q(txn, "PRAGMA table_info(harness_health_recovery_checks)")
      |> Enum.map(fn [_cid, name | _rest] -> name end)

    warnings =
      Txn.q(txn, "PRAGMA table_info(harness_health_recovery_warnings)")
      |> Enum.map(fn [_cid, name | _rest] -> name end)

    unless checks == @checks_columns and warnings == @warnings_columns do
      raise ArgumentError, "incompatible harness health recovery check schema"
    end

    case Txn.q(
           txn,
           "SELECT 1 FROM sqlite_schema WHERE type='index' AND name='harness_health_recovery_check_cycle'"
         ) do
      [[1]] -> :ok
      _ -> raise ArgumentError, "harness health recovery check index is missing"
    end
  end
end
