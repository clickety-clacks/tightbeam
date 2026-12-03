defmodule Tightbeam.SchemaUpgradeRegistryTest do
  use ExUnit.Case, async: true

  alias Tightbeam.Schema
  alias Tightbeam.Schema.UpgradeRegistry

  # Ordered exactly as the guard admitted these stamps before the registry.
  @previous_admission ~w(
    holder-role-provenance-v1-0118
    attest-lifecycle-actor-v1-0117
    session-custody-artifact-process-attribution-v1-0117
    session-custody-v1-0116
    artifact-process-attribution-v1-015
    closed-assignment-cannot-proceed-reconciliation-v1-015
    session-identity-v1-0114
    launch-preparation-evidence-v1-0112
    launch-preparation-boot-v1-0110
    decision-request-row-schema-v2-019
    notice-source-storage-v1-019
    assignment-source-replacement-v1-019
    work-item-delivery-owner-v1-019
    identity-publication-denial-diagnostic-v1-019
    artifact-origin-v1-019
    delivery-owner-reparent-v1-019
    terminal-credential-failure-v1-019
    stale-turn-settlement-v1-019
    cannot-proceed-v1-019
    cursor-provider-addressed-po-v1-020
    cursor-provider-v1-020
    addressed-po-consultation-v1-019
    pi-providers-artifact-content-v1-019
    artifact-content-v1-019
    session-reparent-v1-019
    firehose-r1-v1-019
    row-driven-r1-v1-019
    row-driven-o2-v1-019
    row-driven-o2-pre-liveness-v1-019
    row-driven-admission-v1-019
    row-driven-coverage-v1-019
    row-driven-coverage-pre-liveness-v1-019
    row-driven-waits-v1-019
    row-driven-waits-pre-liveness-v1-019
    row-driven-admission-pre-liveness-v1-019
    row-driven-rules-pre-liveness-v1-019
    identity-universal-root-render-pre-liveness-v1-019
    row-driven-rules-v1-019
    liveness-progress-receipts-v1-019
    identity-universal-root-render-v1-019
    effort-request-exit-v1-019
    notice-batching-v1-019
    notice-batching-pre-liveness-v1-019
    terminal-operator-decision-parity-v1
    terminal-operator-decision-parity-liveness-v1-019
    operator-decision-requests-v1
    model-identity-v1
  )

  test "the registry derives the previous admission list in exact order" do
    assert Schema.guard_compatible_stamps() == @previous_admission
  end

  test "removing any legacy edge changes admission" do
    edges = Schema.legacy_upgrade_edges()

    for edge <- edges do
      assert UpgradeRegistry.admission(List.delete(edges, edge)) != @previous_admission,
             "edge did not affect admission: #{inspect(edge)}"
    end
  end

  test "the guard refuses an unknown global stamp as before" do
    refusal = %{code: "incompatible_schema", observed: "unknown", expected: @previous_admission}

    assert_raise Schema.ShapeError, inspect(refusal), fn ->
      Schema.qualify_guard_stamp!(%{expected_schema: nil}, [["unknown"]])
    end
  end
end
