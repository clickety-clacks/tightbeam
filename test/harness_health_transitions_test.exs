defmodule Tightbeam.HarnessHealthTransitionsTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, HarnessHealth, HarnessHealthTransitions, Schema}

  setup do
    db = :"health_transitions_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Schema.ensure_all(db)
    %{db: db}
  end

  test "cursor follows committed outage and recovery order and preserves observation time", %{
    db: db
  } do
    for {harness, observation_ms} <- [{"claude", 2_000}, {"codex", 1_000}] do
      input = %{
        harness: harness,
        host: "testhost",
        failure_class: "adapter_unavailable",
        evidence_kind: "authoritative-provider",
        observed_at: observation_ms,
        correlation_id: harness <> "-outage",
        cause: "synthetic normalized outage",
        principal: "process:tightbeam"
      }

      assert {:opened, opened} = HarnessHealth.observe(db, input)

      assert {:resolved, resolved} =
               HarnessHealth.resolve(db, %{
                 input
                 | observed_at: observation_ms + 1,
                   correlation_id: harness <> "-recovery",
                   cause: "synthetic normalized recovery"
               })

      assert resolved.id == opened.id
    end

    first = HarnessHealthTransitions.read(db, %{after: 0, limit: 1})
    assert first.hasMore and is_integer(first.asOfMs)

    assert [%{id: incident, cursor: cursor, observationId: opening}] = first.transitions
    assert hd(first.transitions).observedAt == 2_000
    assert hd(first.transitions).transition == "outage"
    assert hd(first.transitions).incidentState == "resolved"
    refute hd(first.transitions).current
    assert first.nextCursor == cursor

    more = HarnessHealthTransitions.read(db, %{after: cursor, limit: 100})
    refute more.hasMore

    assert Enum.map(more.transitions, &{&1.harness, &1.transition}) ==
             [{"claude", "recovery"}, {"codex", "outage"}, {"codex", "recovery"}]

    assert [%{id: ^incident, observationId: recovery, observedAt: 2_001, current: true} | _] =
             more.transitions

    refute recovery == opening

    assert %{transitions: [], nextCursor: last, hasMore: false} =
             HarnessHealthTransitions.read(db, %{after: more.nextCursor, limit: 10})

    assert last == more.nextCursor
  end

  test "rejects unbounded and negative requests", %{db: db} do
    assert %{code: "invalid"} = HarnessHealthTransitions.read(db, %{after: 0, limit: 101})
    assert %{code: "invalid"} = HarnessHealthTransitions.read(db, %{after: -1, limit: 1})
  end

  test "activation watermark and open incidents come from the same read", %{db: db} do
    assert %{nextCursor: 0, openIncidents: []} =
             HarnessHealthTransitions.read(db, %{snapshot: true})

    input = %{
      harness: "claude",
      host: "testhost",
      failure_class: "adapter_unavailable",
      evidence_kind: "authoritative-provider",
      observed_at: 10,
      correlation_id: "open-at-activation",
      cause: "synthetic normalized outage",
      principal: "process:tightbeam"
    }

    assert {:opened, %{id: id, observationId: observation}} = HarnessHealth.observe(db, input)

    assert %{
             nextCursor: cursor,
             openIncidents: [
               %{id: ^id, observationId: ^observation, cursor: cursor, current: true}
             ]
           } = HarnessHealthTransitions.read(db, %{snapshot: true})

    assert {:resolved, _} =
             HarnessHealth.resolve(db, %{
               input
               | observed_at: 11,
                 correlation_id: "recovered-after-activation",
                 cause: "synthetic normalized recovery"
             })

    assert %{transitions: [%{id: ^id, transition: "recovery", observedAt: 11}]} =
             HarnessHealthTransitions.read(db, %{after: cursor, limit: 100})

    # Simulate a legacy fact which lacks the expected assertion/retraction link.
    assert {:ok, []} =
             DB.query(db, "UPDATE condition_facts SET kind='unrelated-fact' WHERE id=?1", [cursor])

    assert %{code: "incomplete_history"} = HarnessHealthTransitions.read(db, %{snapshot: true})

    assert %{code: "incomplete_history"} =
             HarnessHealthTransitions.read(db, %{after: 0, limit: 100})
  end
end
