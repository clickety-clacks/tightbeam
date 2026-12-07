defmodule Tightbeam.HolderProd do
  @moduledoc false

  alias Tightbeam.{DB, HolderProdConfig, Wakes}
  alias Tightbeam.DB.Txn

  @hour_ms 60 * 60 * 1_000
  @sweep_limit 16
  @marker "assignment-holder-prod-v1:"
  @prod_wake "origin='process:tightbeam' AND substr(obligationRef,1,#{byte_size(@marker)})='#{@marker}'"
  @joined_prod_wake "w.origin='process:tightbeam' AND substr(w.obligationRef,1,#{byte_size(@marker)})='#{@marker}'"
  @pending_prod "state='pending' AND deliveredTurnSeq IS NULL AND #{@prod_wake}"

  @ordinary_turn """
  (NOT EXISTS (
    SELECT 1 FROM wakes p WHERE p.deliveredTurnSeq=t.seq AND p.digest=0
      AND p.origin='process:tightbeam' AND substr(p.obligationRef,1,length(?2))=?2
  ) OR EXISTS (
    SELECT 1 FROM wakes w WHERE w.deliveredTurnSeq=t.seq AND w.digest=0
      AND NOT (w.origin='process:tightbeam'
        AND COALESCE(substr(w.obligationRef,1,length(?2))=?2,0))
  ))
  """

  # Custody is distinct from assignment creation and reopening. Remember the
  # current term even if custody later returns to a previous holder.
  def ensure_schema(db) do
    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        Txn.exec(txn, """
        CREATE TABLE IF NOT EXISTS assignment_holder_prod_custody (
          assignmentId TEXT PRIMARY KEY REFERENCES assignments(id),
          changedAt INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS holder_prod_open_assignments
          ON assignments(state) WHERE state='open';
        CREATE INDEX IF NOT EXISTS holder_prod_settled_block
          ON assignment_cannot_proceed(assignmentId, settledAt DESC) WHERE settledAt IS NOT NULL;
        CREATE INDEX IF NOT EXISTS holder_prod_turn_end
          ON turns(sessionKey, endedAt DESC) WHERE endedAt IS NOT NULL;
        CREATE INDEX IF NOT EXISTS holder_prod_legacy_turn_end
          ON turns(assignmentId, sessionKey, endedAt DESC)
          WHERE startedAt IS NULL AND endedAt IS NOT NULL;
        CREATE TABLE IF NOT EXISTS assignment_holder_prod_attempts (
          id INTEGER PRIMARY KEY,
          episodeId TEXT NOT NULL,
          assignmentId TEXT NOT NULL,
          holderKey TEXT NOT NULL,
          repeatNumber INTEGER NOT NULL,
          admittedAt INTEGER NOT NULL,
          wakeId TEXT UNIQUE
        );
        CREATE INDEX IF NOT EXISTS holder_prod_attempt_episode
          ON assignment_holder_prod_attempts(episodeId, id DESC);
        CREATE INDEX IF NOT EXISTS holder_prod_attempt_report_recency
          ON assignment_holder_prod_attempts(admittedAt) WHERE wakeId IS NULL;
        CREATE INDEX IF NOT EXISTS holder_prod_wake_delivery
          ON wakes(firedAt) WHERE deliveredTurnSeq IS NOT NULL
            AND #{@prod_wake};
        CREATE INDEX IF NOT EXISTS holder_prod_pending
          ON wakes(sessionKey) WHERE #{@pending_prod};
        CREATE TABLE IF NOT EXISTS holder_prod_scan_metrics (
          id INTEGER PRIMARY KEY,
          scannedAt INTEGER NOT NULL,
          mode TEXT NOT NULL,
          readerUs INTEGER NOT NULL,
          writerUs INTEGER NOT NULL,
          planned INTEGER NOT NULL,
          admitted INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS holder_prod_scan_time ON holder_prod_scan_metrics(scannedAt);
        """)
      end)

    :ok
  end

  @agent_pending_marker "holder-prod-agent-pending/v1"
  @agent_pending_statement "CREATE INDEX holder_prod_agent_pending_creator ON wakes(creatorSessionKey) WHERE state='pending'"

  @doc false
  def agent_pending_index_statement, do: @agent_pending_statement

  @doc false
  def install_agent_pending_index_v1(db) do
    case DB.transaction(db, fn txn ->
           if Txn.q(txn, "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1", [
                @agent_pending_marker
              ]) == [] do
             Txn.exec(txn, @agent_pending_statement)

             Txn.q(
               txn,
               """
               INSERT INTO supervision_liveness_migrations(migrationId,appliedAt,affectedRows,cause,principal)
               VALUES(?1,?2,0,'release_upgrade','process:tightbeam')
               """,
               [@agent_pending_marker, System.system_time(:millisecond)]
             )
           end

           :ok
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  @doc false
  def retire_unused_indexes_v1(db), do: Tightbeam.Schema.retire_holder_prod_indexes_v1(db)

  def custody_changed_in_txn(txn, assignment_ids, at) do
    Enum.each(assignment_ids, fn id ->
      Txn.q(
        txn,
        """
        INSERT INTO assignment_holder_prod_custody(assignmentId, changedAt) VALUES (?1, ?2)
        ON CONFLICT(assignmentId) DO UPDATE SET changedAt=excluded.changedAt
        """,
        [id, at]
      )

      cancel_pending_in_txn(txn, id)
    end)

    :ok
  end

  def own_notice?(%{origin: "process:tightbeam", obligation_ref: @marker <> _}), do: true
  def own_notice?(_wake), do: false

  def cancel_pending_in_txn(txn, assignment_id) do
    for [id] <-
          Txn.q(
            txn,
            """
            SELECT wakeId FROM wakes
            WHERE assignmentId=?1 AND state='pending' AND deliveredTurnSeq IS NULL
              AND origin='process:tightbeam' AND substr(obligationRef,1,length(?2))=?2
            """,
            [assignment_id, @marker]
          ) do
      cancel_in_txn(txn, id)
    end

    :ok
  end

  def prepare_in_txn(txn, wake, at) do
    if own_notice?(wake) do
      if current_source?(txn, wake, at) do
        true
      else
        cancel_in_txn(txn, wake.wake_id)
        false
      end
    else
      true
    end
  end

  defp current_source?(txn, wake, at) do
    with true <- is_binary(wake.assignment_id),
         %{mode: "sending"} = settings <- HolderProdConfig.scheduler_settings(txn),
         [%{holder: holder, episode: episode, wake: id, since: since, possible: true}] <-
           candidates(txn, wake.assignment_id, at, false),
         true <-
           holder == wake.session_key and episode == wake.obligation_ref and id == wake.wake_id,
         true <- wake.prompt == prod_prompt(txn, holder, settings),
         true <- delivered_in_hour(txn, at) < settings.cap do
      last_sent =
        case Txn.q(
               txn,
               """
               SELECT w.firedAt FROM assignment_holder_prod_attempts n
               JOIN wakes w ON w.wakeId=n.wakeId
               WHERE n.episodeId=?1 AND w.deliveredTurnSeq IS NOT NULL
               ORDER BY n.id DESC LIMIT 1
               """,
               [episode]
             ) do
          [[sent_at]] -> sent_at
          [] -> nil
        end

      quiet_until(since, last_sent, settings) <= at
    else
      _ -> false
    end
  end

  defp cancel_in_txn(txn, wake_id) do
    unless Wakes.cancel_in_txn(txn, %{
             wake_id: wake_id,
             requester: %{kind: "process", id: "tightbeam:rail-remedy"},
             reason_kind: "superseded",
             causal_source: %{kind: "wake", id: wake_id},
             outcome: %{kind: "no_replacement"}
           }) do
      raise DB.Error, message: "holder prod supersession did not commit: #{wake_id}"
    end
  end

  # Judge the holder once. Every pending wake it created covers the agent,
  # including wakes addressed elsewhere or linked to a different obligation.
  # Admission history stays in the existing table, with an agent episode key.
  @candidates """
  WITH holders AS MATERIALIZED (
    SELECT a.holderKey, s.ownerUserId, s.harness, s.host, MIN(a.id) AS id,
           MAX(MAX(a.openedAt,COALESCE(c.changedAt,0))) AS openedSince
    FROM assignments a JOIN sessions s ON s.sessionKey=a.holderKey AND s.state='active'
    LEFT JOIN assignment_holder_prod_custody c ON c.assignmentId=a.id
    WHERE a.state='open' /* holder_filter */
    GROUP BY a.holderKey
  ), quiet_starts AS (
    SELECT h.*,
      MAX(h.openedSince,
        COALESCE((SELECT ts FROM attests WHERE bySession=h.holderKey
                  ORDER BY ts DESC,id DESC LIMIT 1),0),
        COALESCE((SELECT createdAt FROM wakes WHERE creatorSessionKey=h.holderKey
                  ORDER BY createdAt DESC,wakeId DESC LIMIT 1),0),
        COALESCE((SELECT MAX(createdAt) FROM artifacts WHERE createdBySession=h.holderKey),0),
        COALESCE((SELECT raisedAt FROM decision_requests WHERE raiserSessionKey=h.holderKey
                  ORDER BY raisedAt DESC,id DESC LIMIT 1),0),
        COALESCE((SELECT t.endedAt FROM turns t INDEXED BY holder_prod_turn_end
                  WHERE t.sessionKey=h.holderKey AND t.endedAt IS NOT NULL AND #{@ordinary_turn}
                  ORDER BY t.endedAt DESC LIMIT 1),0)
      ) AS quietSince
    FROM holders h
  ), episodes AS (
    SELECT quiet_starts.*, ?2 || 'agent:' || holderKey || ':' || quietSince AS episodeId
    FROM quiet_starts
  )
  SELECT e.id,e.holderKey,a.workItemId,e.ownerUserId,e.quietSince,e.episodeId,
         p.wakeId,p.state,last.repeatNumber,
         CASE WHEN last.wakeId IS NULL THEN last.admittedAt
              WHEN p.deliveredTurnSeq IS NOT NULL THEN p.firedAt END,
         NOT EXISTS (
           SELECT 1 FROM turns t INDEXED BY turns_pending
           WHERE t.sessionKey=e.holderKey
             AND t.status IN ('queued','running')
             AND (t.status='running' OR t.seq IS NOT p.deliveredTurnSeq)
         ) AND NOT EXISTS (
           SELECT 1 FROM wakes w INDEXED BY holder_prod_agent_pending_creator
           WHERE w.creatorSessionKey=e.holderKey AND w.state='pending'
         ) AND NOT EXISTS (
           SELECT 1 FROM harness_park_fences f
           WHERE f.adapterKey=e.harness || ':shared@' || e.host
         ) AND NOT EXISTS (
           SELECT 1 FROM harness_processes hp
           WHERE hp.adapterKey=e.harness || ':shared@' || e.host
             AND hp.resolvedAt IS NULL
             AND hp.state IN ('park_requested','kill_failed')
         ) AS possible
  FROM episodes e JOIN assignments a ON a.id=e.id
  LEFT JOIN assignment_holder_prod_attempts last ON last.id=(
    SELECT n.id FROM assignment_holder_prod_attempts n
    LEFT JOIN wakes w ON w.wakeId=n.wakeId
    WHERE n.episodeId=e.episodeId AND (
      (?4=1 AND n.wakeId IS NULL) OR
      (?4=0 AND (w.state='pending' OR w.deliveredTurnSeq IS NOT NULL))
    )
    ORDER BY n.id DESC LIMIT 1
  )
  LEFT JOIN wakes p ON p.wakeId=last.wakeId
  """

  @doc false
  def sweep(db, at) do
    {reader_us, result} = :timer.tc(fn -> DB.read_transaction(db, &plan(&1, at)) end)

    case result do
      {:ok, {%{mode: "off"}, [], []}} ->
        {:ok, {"off", 0}}

      {:ok, {settings, stale_wake_ids, selected}} ->
        DB.transaction(db, fn txn ->
          {writer_us, {mode, count}} =
            :timer.tc(fn -> commit(txn, at, settings, stale_wake_ids, selected) end)

          record_scan(txn, at, mode, reader_us, writer_us, length(selected), count)
          {mode, count}
        end)

      {:error, _error} = error ->
        error
    end
  end

  defp record_scan(txn, at, mode, reader_us, writer_us, planned, admitted) do
    Txn.q(
      txn,
      """
      INSERT INTO holder_prod_scan_metrics(scannedAt, mode, readerUs, writerUs, planned, admitted)
      VALUES (?1,?2,?3,?4,?5,?6)
      """,
      [at, mode, reader_us, writer_us, planned, admitted]
    )

    Txn.q(txn, "DELETE FROM holder_prod_scan_metrics WHERE scannedAt < ?1", [
      at - 7 * 24 * @hour_ms
    ])
  end

  # The global candidate scan runs on a read snapshot. Only the selected
  # assignments are rechecked on the writer, with the live settings and
  # remaining budget from the same transaction as the admissions.
  defp plan(txn, at) do
    settings = HolderProdConfig.scheduler_settings(txn)

    if settings.mode == "off" do
      {settings, [], []}
    else
      stale_wake_ids = stale_pending_wake_ids(txn, at)
      slots = slots(txn, at, settings, length(stale_wake_ids))

      selected =
        if slots > 0 do
          report_only = settings.mode == "report-only"
          pending = if report_only, do: MapSet.new(), else: pending_holders(txn)

          txn
          |> candidates(nil, at, report_only)
          |> Enum.filter(fn candidate ->
            due?(candidate, settings, at) and not MapSet.member?(pending, candidate.holder)
          end)
          |> Enum.sort_by(&{&1.repeat || -1, &1.since, &1.id})
          |> Enum.uniq_by(& &1.holder)
          |> Enum.take(slots)
        else
          []
        end

      {settings, stale_wake_ids, selected}
    end
  end

  defp commit(_txn, _at, settings, [], []), do: {settings.mode, 0}

  defp commit(txn, at, planned_settings, stale_wake_ids, selected) do
    settings = HolderProdConfig.scheduler_settings(txn)
    report_only = settings.mode == "report-only"

    count =
      if settings == planned_settings do
        Enum.each(stale_wake_ids, fn wake_id ->
          case pending_prod_wake(txn, wake_id) do
            nil ->
              :ok

            wake ->
              unless current_source?(txn, wake, at), do: cancel_in_txn(txn, wake_id)
          end
        end)

        selected
        |> Enum.take(slots(txn, at, settings))
        |> Enum.count(fn %{id: id, holder: holder, episode: episode} ->
          with [%{holder: ^holder, episode: ^episode} = candidate] <-
                 candidates(txn, id, at, report_only),
               true <- due?(candidate, settings, at),
               true <- report_only or not pending_holder?(txn, holder) do
            admit_in_txn(txn, candidate, at, settings)
            true
          else
            _ -> false
          end
        end)
      else
        0
      end

    # Keep the timer decision with the read pass. A concurrently committed
    # settings change independently queues another pass after commit.
    {settings.mode, count}
  end

  defp stale_pending_wake_ids(txn, at) do
    txn
    |> pending_prod_wakes()
    |> Enum.reject(&current_source?(txn, &1, at))
    |> Enum.map(& &1.wake_id)
  end

  defp pending_prod_wakes(txn) do
    txn
    |> Txn.q("""
    SELECT wakeId, sessionKey, assignmentId, obligationRef, prompt, origin
    FROM wakes INDEXED BY holder_prod_pending
    WHERE #{@pending_prod}
    ORDER BY wakeId
    """)
    |> Enum.map(&pending_prod_row/1)
  end

  defp pending_prod_wake(txn, wake_id) do
    case Txn.q(
           txn,
           """
           SELECT wakeId, sessionKey, assignmentId, obligationRef, prompt, origin
           FROM wakes
           WHERE wakeId=?1 AND #{@pending_prod}
           """,
           [wake_id]
         ) do
      [row] -> pending_prod_row(row)
      [] -> nil
    end
  end

  defp pending_prod_row([wake_id, session_key, assignment_id, obligation_ref, prompt, origin]) do
    %{
      wake_id: wake_id,
      session_key: session_key,
      assignment_id: assignment_id,
      obligation_ref: obligation_ref,
      prompt: prompt,
      origin: origin
    }
  end

  defp due?(candidate, settings, at) do
    candidate.possible and candidate.state != "pending" and
      quiet_until(candidate.since, candidate.sent_at, settings) <= at
  end

  defp quiet_until(since, last_sent, settings),
    do: max(since, last_sent || 0) + settings.quiet_minutes * 60_000

  defp pending_holders(txn) do
    txn
    |> Txn.q("""
    SELECT sessionKey FROM wakes INDEXED BY holder_prod_pending WHERE #{@pending_prod}
    UNION
    SELECT t.sessionKey FROM turns t INDEXED BY turns_pending
    CROSS JOIN wakes w INDEXED BY wakes_delivered_turn ON w.deliveredTurnSeq=t.seq
    WHERE t.status='queued' AND t.status IN ('queued','running') AND #{@joined_prod_wake}
    """)
    |> MapSet.new(&hd/1)
  end

  defp pending_holder?(txn, holder) do
    Txn.q(
      txn,
      """
      SELECT 1 FROM wakes INDEXED BY holder_prod_pending
      WHERE sessionKey=?1 AND #{@pending_prod}
      UNION ALL
      SELECT 1 FROM turns t INDEXED BY turns_pending
      CROSS JOIN wakes w INDEXED BY wakes_delivered_turn ON w.deliveredTurnSeq=t.seq
      WHERE t.status='queued' AND t.status IN ('queued','running')
        AND t.sessionKey=?1 AND #{@joined_prod_wake}
      LIMIT 1
      """,
      [holder]
    ) != []
  end

  defp slots(txn, at, settings, freed_pending \\ 0)
  defp slots(_txn, _at, %{mode: "off"}, _freed_pending), do: 0

  defp slots(txn, at, settings, freed_pending) do
    used =
      if settings.mode == "report-only" do
        [[n]] =
          Txn.q(
            txn,
            """
            SELECT COUNT(*) FROM assignment_holder_prod_attempts
            WHERE wakeId IS NULL AND admittedAt>?1
            """,
            [at - @hour_ms]
          )

        n
      else
        [[reserved]] =
          Txn.q(txn, """
          SELECT COUNT(*) FROM wakes INDEXED BY holder_prod_pending WHERE #{@pending_prod}
          """)

        max(0, reserved - freed_pending) + delivered_in_hour(txn, at)
      end

    max(0, min(settings.cap - used, @sweep_limit))
  end

  # The rolling hour uses actual delivery time, so delayed reservations
  # cannot burst past the cap. Report-only uses a separate simulated budget.
  defp delivered_in_hour(txn, at) do
    [[count]] =
      Txn.q(
        txn,
        """
        SELECT COUNT(*) FROM wakes INDEXED BY holder_prod_wake_delivery
        WHERE firedAt>?1 AND deliveredTurnSeq IS NOT NULL AND #{@prod_wake}
        """,
        [at - @hour_ms]
      )

    count
  end

  defp admit_in_txn(txn, candidate, at, settings) do
    repeat = (candidate.repeat || -1) + 1

    wake_id =
      if settings.mode == "report-only" do
        Tightbeam.EventLog.lifecycle_in_txn(
          txn,
          "holder_prod_would_send",
          candidate.id,
          JSON.encode!(%{
            episodeId: candidate.episode,
            repeatNumber: repeat,
            at: at
          })
        )

        nil
      else
        wake =
          Wakes.schedule_in_txn(txn, %{
            session_key: candidate.holder,
            origin: "process:tightbeam",
            owner_user_id: candidate.owner,
            assignment_id: candidate.id,
            work_item_id: candidate.item,
            activity_assignment_id: nil,
            due_at: at,
            class: "fyi",
            obligation_ref: candidate.episode,
            prompt: prod_prompt(txn, candidate.holder, settings)
          })

        wake.wake_id
      end

    Txn.q(
      txn,
      """
      INSERT INTO assignment_holder_prod_attempts(episodeId, assignmentId, holderKey, repeatNumber, admittedAt, wakeId)
      VALUES (?1,?2,?3,?4,?5,?6)
      """,
      [candidate.episode, candidate.id, candidate.holder, repeat, at, wake_id]
    )
  end

  defp prod_prompt(txn, holder, settings) do
    assignments =
      Txn.q(
        txn,
        "SELECT id,subject FROM assignments WHERE holderKey=?1 AND state='open' ORDER BY id",
        [
          holder
        ]
      )
      |> Enum.map_join("\n", fn [id, title] -> "#{id}: #{title}" end)

    [[assignment_id | _] | _] =
      Txn.q(txn, "SELECT id FROM assignments WHERE holderKey=?1 AND state='open' ORDER BY id", [
        holder
      ])

    """
    You have been quiet for at least #{settings.quiet_minutes} minutes with these open assignments:
    #{assignments}
    Record a wait, take the next step, or raise a block with your opener.
    Any pending wake you create covers the agent; one holder-level wait is enough.
    A wait that already fired must be re-armed if you are still waiting. Saying you are waiting without recording a wait does not count; you will be prodded again.
    If you're standing by for incoming work, record one holder-level wait (no --assignment) with a reason, and re-arm it when it fires:
    tightbeam wake --session '#{holder}' --after 3h --wait-reason "Standing by for incoming work" --prompt "Read incoming work; if still standing by, re-arm this holder-level wait"
    Replace the placeholders in the matching command:
    Fact (holder-level):
    tightbeam wake --session '#{holder}' --when-fact <kind> --when-scope <scope> --fallback-after 3h --wait-reason "Waiting for <event>" --prompt "Read the event and continue the work"
    Record (example: another assignment closing; name one of your open assignments):
    tightbeam wake --session '#{holder}' --assignment #{assignment_id} --predicate '{"conditions":[{"fact":"assignment.state","op":"eq","value":"closed"}],"bindings":{"assignmentId":"<resolver-assignment-id>"},"resolverRef":{"kind":"assignment","id":"<resolver-assignment-id>"}}' --fallback-after 3h --wait-reason "Waiting for <resolver>" --prompt "Read the resolver result and continue the work"
    External event with no record to notify you (holder-level):
    tightbeam wake --session '#{holder}' --after 3h --wait-reason "Waiting for <external event>" --prompt "Check the external event and continue the work"
    If you are stuck, tell your opener or run:
    tightbeam attest #{assignment_id} --kind cannot-proceed --note "<what is blocking you>"
    If the work is done, attest completion.
    """
  end

  def evidence(db, assignment_id, holder) do
    {:ok, result} =
      DB.read_transaction(db, fn txn ->
        case candidates(txn, assignment_id, System.system_time(:millisecond), false) do
          [%{holder: ^holder, possible: true} = p] ->
            {wake_id, repeat, state} = evidence_attempt(txn, p.episode)

            %{
              holderSessionKey: holder,
              quietSince: p.since,
              episodeId: p.episode,
              wakeId: wake_id,
              repeatNumber: repeat,
              state: state
            }

          _ ->
            nil
        end
      end)

    result
  end

  # Failed or canceled attempts remain observable. Admission ignores them when
  # calculating spacing, since they never delivered a nudge.
  defp evidence_attempt(txn, episode) do
    case Txn.q(
           txn,
           """
           SELECT w.wakeId, n.repeatNumber,
                  CASE WHEN w.deliveredTurnSeq IS NOT NULL THEN 'delivered'
                       WHEN w.state='fired' THEN 'undelivered' ELSE w.state END
           FROM assignment_holder_prod_attempts n JOIN wakes w ON w.wakeId=n.wakeId
           WHERE n.episodeId=?1
           ORDER BY (w.state='pending') DESC, n.id DESC LIMIT 1
           """,
           [episode]
         ) do
      [[wake_id, repeat, state]] -> {wake_id, repeat, state}
      [] -> {nil, nil, "scheduled"}
    end
  end

  @single_candidate String.replace(
                      @candidates,
                      "/* holder_filter */",
                      "AND a.holderKey=(SELECT holderKey FROM assignments WHERE id=?1 AND state='open')"
                    )

  @doc false
  def candidate_queries, do: [@candidates, @single_candidate]

  defp candidates(txn, assignment_id, at, report_only) do
    query = if is_nil(assignment_id), do: @candidates, else: @single_candidate

    txn
    |> Txn.q(query, [
      assignment_id,
      @marker,
      at,
      if(report_only, do: 1, else: 0)
    ])
    |> Enum.map(fn [
                     id,
                     holder,
                     item,
                     owner,
                     since,
                     episode,
                     wake,
                     state,
                     repeat,
                     sent_at,
                     possible
                   ] ->
      %{
        id: id,
        holder: holder,
        item: item,
        owner: owner,
        since: since,
        episode: episode,
        wake: wake,
        state: state,
        repeat: repeat,
        sent_at: sent_at,
        possible: possible == 1
      }
    end)
  end
end
