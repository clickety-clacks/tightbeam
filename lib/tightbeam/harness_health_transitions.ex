defmodule Tightbeam.HarnessHealthTransitions do
  @moduledoc """
  Bounded replay of normalized adapter outage and recovery observations.

  The condition fact ID gives commit order. Observation time comes from the
  linked health observation. The incident table supplies current state.
  """

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  @transitions """
  WITH incident_transitions AS (
    SELECT openedFactId AS cursor, id, harness, host, 'outage' AS transition,
           openObservationId AS observationId, state AS incidentState
    FROM harness_health_incidents
    WHERE failureClass = 'adapter_unavailable'
    UNION ALL
    SELECT resolvedFactId, id, harness, host, 'recovery',
           resolutionObservationId, state
    FROM harness_health_incidents
    WHERE failureClass = 'adapter_unavailable' AND state = 'resolved'
  ),
  transitions AS (
    SELECT t.*, o.observedAt
    FROM incident_transitions t
    JOIN condition_facts f ON f.id = t.cursor
      AND f.kind = CASE t.transition
        WHEN 'outage' THEN 'harness-adapter-unavailable'
        ELSE 'harness-adapter-restored'
      END
    JOIN harness_health_observations o ON o.id = t.observationId
      AND o.incidentId = t.id
      AND o.harness = t.harness AND o.host = t.host AND o.failureClass = 'adapter_unavailable'
  )
  """

  @page @transitions <>
          """
          SELECT t.cursor, t.id, t.harness, t.host, t.transition,
                 t.observationId, t.observedAt, t.incidentState,
                 NOT EXISTS (
                   SELECT 1 FROM transitions later
                   WHERE later.harness = t.harness AND later.host = t.host
                     AND later.cursor > t.cursor
                 )
          FROM transitions t
          WHERE t.cursor > ?1
          ORDER BY t.cursor
          LIMIT ?2
          """

  @open @transitions <>
          """
          SELECT cursor, id, harness, host, transition, observationId, observedAt, incidentState, 1
          FROM transitions
          WHERE transition = 'outage' AND incidentState = 'open'
          ORDER BY cursor
          """

  @incomplete @transitions <>
                """
                SELECT EXISTS(
                  SELECT 1 FROM incident_transitions i
                  WHERE (i.cursor IS NULL OR i.cursor > ?1) AND NOT EXISTS (
                    SELECT 1 FROM transitions t WHERE t.id = i.id AND t.transition = i.transition
                  )
                )
                """

  def read(db, %{snapshot: true} = params) when map_size(params) == 1 do
    {:ok, snapshot} =
      DB.transaction(db, fn txn ->
        if incomplete?(txn, 0) do
          incomplete()
        else
          as_of_ms = System.system_time(:millisecond)

          [[cursor]] =
            Txn.q(txn, @transitions <> "SELECT COALESCE(MAX(cursor), 0) FROM transitions")

          events = txn |> Txn.q(@open) |> Enum.map(&event/1)
          %{asOfMs: as_of_ms, nextCursor: cursor, openIncidents: events}
        end
      end)

    snapshot
  end

  def read(db, %{after: cursor, limit: limit} = params)
      when map_size(params) == 2 and is_integer(cursor) and cursor >= 0 and
             cursor <= 9_223_372_036_854_775_807 and is_integer(limit) and limit in 1..100 do
    {:ok, result} =
      DB.transaction(db, fn txn ->
        if incomplete?(txn, cursor) do
          incomplete()
        else
          page(txn, cursor, limit)
        end
      end)

    result
  end

  defp incomplete?(txn, cursor), do: Txn.q(txn, @incomplete, [cursor]) == [[1]]

  defp incomplete do
    %{
      code: "incomplete_history",
      message: "a normalized health transition lacks its linked evidence"
    }
  end

  defp page(txn, cursor, limit) do
    as_of_ms = System.system_time(:millisecond)
    rows = Txn.q(txn, @page, [cursor, limit + 1])
    events = Enum.map(Enum.take(rows, limit), &event/1)

    last_cursor =
      case List.last(events) do
        nil -> cursor
        row -> row.cursor
      end

    %{
      asOfMs: as_of_ms,
      nextCursor: last_cursor,
      hasMore: length(rows) > limit,
      transitions: events
    }
  end

  def read(_db, _params) do
    %{
      code: "invalid",
      message: "supply snapshot or a nonnegative after cursor with a limit of 1 to 100"
    }
  end

  defp event([cursor, id, harness, host, transition, observation, observed_at, state, current]) do
    %{
      cursor: cursor,
      id: id,
      harness: harness,
      host: host,
      transition: transition,
      observationId: observation,
      observedAt: observed_at,
      incidentState: state,
      current: current == 1
    }
  end
end
