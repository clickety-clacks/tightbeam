defmodule Tightbeam.HarnessHealth.FenceProbe do
  @moduledoc false

  require Logger

  alias Tightbeam.{AccountSelection, DB, ErrorDiagnostic, EventLog, Id, Wakes}
  alias Tightbeam.DB.Txn
  alias Tightbeam.HarnessHealth.{RecoverySchedule, RecoveryScheduler}

  @callbacks Application.compile_env!(:tightbeam, :account_fence_probe_callbacks)

  @candidates """
  SELECT account.id,account.slot,account.rowVersion,account.harness,account.host,
         due.requestedAt,fence.generation,COALESCE(serving.revision,0) AS servingRevision,
         (SELECT session.model FROM sessions session
          WHERE session.harness=account.harness AND session.host=account.host
            AND session.state='active' AND session.model IS NOT NULL AND session.model!=''
          ORDER BY NOT EXISTS (
            SELECT 1 FROM turns queued WHERE queued.sessionKey=session.sessionKey AND queued.status='queued'
              AND queued.status IN ('queued','running')
          ), session.sessionKey LIMIT 1) AS model
  FROM account_recovery_due due JOIN provider_accounts account ON account.id=due.accountId
  JOIN harness_park_fences fence ON fence.adapterKey=account.harness || ':shared@' || account.host
  JOIN account_route_parks park ON park.adapterKey=fence.adapterKey
  LEFT JOIN account_serving serving ON serving.harness=account.harness AND serving.host=account.host
  WHERE account.enabled=1 AND account.loginState='signed_in'
    AND (account.kind='subscription' OR (account.kind='api_key' AND account.slot='shared'))
    AND NOT EXISTS (SELECT 1 FROM account_fence_probe_runs run WHERE run.accountId=account.id)
    AND NOT EXISTS (
      SELECT 1 FROM harness_park_fence_owners owner
      WHERE owner.closePending=1 AND (
        owner.adapterKey=fence.adapterKey OR owner.adapterKey IN (
          SELECT slot.harness || ':' || slot.slot || '@' || slot.host FROM provider_accounts slot
          WHERE slot.harness=account.harness AND slot.host=account.host
        )
      )
    )
    AND NOT EXISTS (
      SELECT 1 FROM harness_health_incidents incident
      WHERE incident.harness=account.harness AND incident.host=account.host
        AND incident.state='open' AND incident.failureClass='rate-limit-dead'
    )
    AND NOT EXISTS (
      SELECT 1 FROM harness_processes process
      WHERE process.harness=account.harness AND process.host=account.host AND process.resolvedAt IS NULL
        AND process.state IN ('launching','running','park_requested','kill_failed')
    )
  """

  def next_due_at(db) do
    if Tightbeam.AccountSelectionReads.recovery_storage?(db) do
      {:ok, [[at]]} =
        DB.query(db, """
        SELECT MIN(requestedAt) FROM (#{@candidates}) WHERE model IS NOT NULL
        """)

      at
    end
  end

  def recover_running(db) do
    if Tightbeam.AccountSelectionReads.recovery_storage?(db) do
      DB.execute(db, "DELETE FROM account_fence_probe_runs")
    else
      :ok
    end
  end

  def start_due(db, base_dir, task_sup) do
    now = System.system_time(:millisecond)
    {:ok, checks} = DB.transaction(db, &claim_due_in_txn(&1, now))

    Enum.each(checks, fn check ->
      case Task.Supervisor.start_child(task_sup, fn ->
             DB.owed_work()

             {outcome, _excerpt} =
               callback(:probe, [base_dir, db, check.route, RecoverySchedule.probe_timeout_ms()])

             finish(db, check, outcome)
           end) do
        {:ok, _pid} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "account fence probe could not start (#{start_failure(reason)}); recorded inconclusive"
          )

          finish(db, check, :inconclusive)
      end
    end)
  end

  # Task.Supervisor refuses with a bare atom such as :max_children.
  defp start_failure(reason) when is_atom(reason), do: "error #{reason}"
  defp start_failure(reason), do: ErrorDiagnostic.log_summary(:error, reason)

  def claim_due_in_txn(txn, now) do
    if Tightbeam.AccountSelectionReads.recovery_storage?(txn) do
      Txn.q(
        txn,
        """
        SELECT * FROM (#{@candidates}) WHERE model IS NOT NULL AND requestedAt<=?1
        ORDER BY requestedAt,id
        """,
        [now]
      )
      |> Enum.map(fn [id, slot, version, harness, host, requested, generation, revision, model] ->
        token = Id.uuid4()

        Txn.q(txn, "INSERT INTO account_fence_probe_runs(accountId,token) VALUES (?1,?2)", [
          id,
          token
        ])

        %{
          route: %{
            "accountId" => id,
            "accountVersion" => version,
            "sharedAccount" => slot,
            "harness" => harness,
            "host" => host,
            "model" => model
          },
          token: token,
          requested_at: requested,
          started_at: now,
          fence_generation: generation,
          serving_revision: revision
        }
      end)
    else
      []
    end
  end

  defp finish(db, check, outcome) do
    {:ok, result} =
      DB.transaction(
        db,
        &finish_in_txn(&1, check, outcome, System.system_time(:millisecond))
      )

    if result == :released or match?({:released, _}, result) do
      route = check.route

      callback(:release_circuit, [route])

      case result do
        {:released, correlation} ->
          Wakes.redeliver_cycle_release(db, correlation, route["harness"], route["host"])

        :released ->
          :ok
      end
    end

    RecoveryScheduler.refresh()
  end

  def finish_in_txn(txn, check, outcome, now) do
    %{"accountId" => account_id, "harness" => harness, "host" => host} = check.route
    key = {harness, "shared", host}

    Txn.q(txn, "DELETE FROM account_fence_probe_runs WHERE accountId=?1 AND token=?2", [
      account_id,
      check.token
    ])

    if Txn.changes(txn) == 1 do
      accepted? = outcome == :succeeded and valid_proof?(txn, check, key)

      Txn.q(txn, "DELETE FROM account_recovery_due WHERE accountId=?1 AND requestedAt=?2", [
        account_id,
        check.requested_at
      ])

      EventLog.lifecycle_in_txn(
        txn,
        "account_fence_probe_completed",
        account_id,
        JSON.encode!(%{outcome: outcome, released: accepted?})
      )

      if accepted? do
        :ok = AccountSelection.accept_recovery_in_txn(txn, account_id, harness, host, now)

        correlation =
          Tightbeam.HarnessHealth.resolve_account_auth_probe_in_txn(
            txn,
            harness,
            host,
            check.token,
            now
          )

        :ok = callback(:complete_park, [txn, key])
        :ok = callback(:resume_queued, [txn, harness, host])
        if correlation, do: {:released, correlation}, else: :released
      else
        :held
      end
    else
      :stale
    end
  end

  defp callback(key, args) do
    {module, function} = Keyword.fetch!(@callbacks, key)
    apply(module, function, args)
  end

  defp valid_proof?(txn, check, key) do
    route = check.route

    callback(:route_parked?, [txn, key]) and
      Tightbeam.HarnessRouteCustody.route_settled_in_txn?(txn, route["harness"], route["host"]) and
      Txn.q(
        txn,
        """
        SELECT 1 FROM (#{@candidates}) candidate
        WHERE candidate.id=?1 AND candidate.rowVersion=?2 AND candidate.generation=?3
          AND candidate.servingRevision=?4 AND candidate.requestedAt=?5
          AND NOT EXISTS (
            SELECT 1 FROM account_limits standing
            WHERE standing.accountId=?1 AND standing.scope='account' AND standing.lastObservedAt>=?6
          )
        """,
        [
          route["accountId"],
          route["accountVersion"],
          check.fence_generation,
          check.serving_revision,
          check.requested_at,
          check.started_at
        ]
      ) == [[1]]
  end
end
