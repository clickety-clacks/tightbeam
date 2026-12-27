import Config

if System.get_env("TIGHTBEAM_BOOKWORM_BUILD") == "1" do
  config :exqlite, :force_build, true
end

config :tightbeam, :escalation_decision_deadline_ms, 86_400_000

config :tightbeam, :ledger_callbacks,
  decorate_prompt: {Tightbeam.HarklightLifecycle, :decorate_turn_in_txn},
  measure_finish: {Tightbeam.HolderProd.TurnFinishMetrics, :measure},
  claim_account_trial: {Tightbeam.RateLimitReset, :claim_account_trial_in_txn},
  finish_account_trial: {Tightbeam.RateLimitReset, :finish_ledger_account_trial_in_txn}

config :tightbeam, :account_capacity_service, Tightbeam.Capacity.Service

config :tightbeam, :account_plan_key_harnesses, {Tightbeam.Harness, :plan_key_harnesses}

config :tightbeam, :account_fence_probe_callbacks,
  probe: {Tightbeam.Harness.RecoveryProbe, :run_route},
  probe_supported?: {Tightbeam.Harness.RecoveryProbe, :supported_harness?},
  release_circuit: {Tightbeam.AdapterCoordinator, :release_account_recovery_circuit},
  route_parked?: {Tightbeam.HarnessProcess, :route_parked_in_txn?},
  begin_park: {Tightbeam.HarnessProcess, :begin_account_route_park_in_txn},
  complete_park: {Tightbeam.HarnessProcess, :complete_proven_park_in_txn},
  resume_queued: {Tightbeam.HarnessProcess, :resume_queued_in_txn}

# Compaction uses the host's existing gateway ACP access. The selected model
# must be offered in the exact host/harness catalog and cheaper than the source.
config :tightbeam, :harness_switch_context_enabled, true
config :tightbeam, :harklight_pending_open_enabled, false
config :tightbeam, :harklight_shared_feed, false

# Where the tightbeam/updates sentinel reads the latest published release.
config :tightbeam,
       :update_feed_url,
       "https://api.github.com/repos/clickety-clacks/tightbeam/releases/latest"

# GET /api/work-item-indicators; off means the route answers as if it did not exist.
config :tightbeam, :work_item_indicators_enabled, false

# Steer Current Turn: session-control `steer_current_run`; off answers steer_unsupported.
config :tightbeam, :steer_current_turn, false

source = %{
  source_model: "gpt-6-sol",
  source_model_contexts: [nil],
  source_context_tier: "standard-short",
  compactor_context_tier: "standard-short",
  source_processing_tier: "default",
  compactor_processing_tier: "default",
  source_input_usd_per_million: 2.0,
  source_output_usd_per_million: 10.0,
  source_price_url: "https://developers.openai.com/api/docs/models/gpt-6-sol",
  price_unit: "USD per 1M text tokens",
  checked_on: "2026-11-21"
}

config :tightbeam, :harness_switch_context, %{
  compactors: [
    %{
      route: :codex_acp,
      harness: Tightbeam.Harness.Codex,
      model: "gpt-6-luna",
      effort: "low",
      max_output_tokens: 16_000,
      protocol_overhead_bytes_upper: 512,
      source_applicability: [
        Map.merge(source, %{
          compactor_model: "gpt-6-luna",
          compactor_input_usd_per_million: 0.1,
          compactor_output_usd_per_million: 0.5,
          compactor_price_url: "https://developers.openai.com/api/docs/models/gpt-6-luna"
        })
      ]
    },
    %{
      route: :acp,
      harness: Tightbeam.Harness.Claude,
      model: "claude-haiku-5-5",
      effort: "low",
      max_output_tokens: 16_000,
      protocol_overhead_bytes_upper: 512,
      # Use the higher of Haiku's two published rates as the price bound.
      source_applicability: [
        Map.merge(source, %{
          compactor_model: "claude-haiku-5-5",
          compactor_input_usd_per_million: 0.5,
          compactor_output_usd_per_million: 2.5,
          compactor_price_url: "https://platform.claude.com/docs/en/models/haiku-5-5/overview"
        })
      ]
    }
  ]
}

# Follow-up kinds whose handlers live above the recognition worker. The worker
# only looks kinds up by name; this is where the build wires them in.
config :tightbeam, :recognition_kinds, %{
  "filing-remedy" => Tightbeam.FilingRemedy.Data,
  "row-reaction-assign" => Tightbeam.RowReactions.Assign
}

config :tightbeam, :db_owner_adapters,
  transaction_followups: Tightbeam.Recognition,
  row_capture: Tightbeam.RowReactions.Capture,
  audit_worker: Tightbeam.DispatchAudit,
  owner_registrations: [Tightbeam.DispatchAudit, Tightbeam.Recognition, Tightbeam.FilingRemedy]

config :tightbeam, :db_admission_adapter, Tightbeam.LiveBaseAdmission
config :tightbeam, :delivery_admission_adapter, Tightbeam.Delivery.AdmissionEffects

if config_env() == :test do
  import_config "test.exs"
end
