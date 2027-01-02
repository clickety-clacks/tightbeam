defmodule Tightbeam.Schema.UpgradePlan do
  @moduledoc false

  alias Tightbeam.{
    DB,
    ProviderAccounts,
    Recognition,
    SentinelSubscriptions,
    ToolCalls,
    TurnEvents
  }

  alias Tightbeam.DB.Txn
  alias Tightbeam.Schema
  alias Tightbeam.Schema.RouteIdentifiers

  @marker_tables [
    terminal_decision_parity: "decision_request_terminal_epoch",
    sentinel_subscriptions: "subscription_schema",
    harklight_pending_supersedes: "harklight_pending_supersedes_migration",
    harklight_account_identity: "harklight_account_keys_v2",
    harklight_item_identity: "harklight_item_keys_v2",
    tool_call_transition: "tool_call_transition_migration",
    tool_call_full_output: "tool_call_full_output_migration",
    turn_events: "turn_event_migration",
    supervision_receipt_cancellation: "supervision_receipt_cancellation_epoch",
    wake_delivery: "wake_delivery_backfill",
    hot_query_indexes: "hot_query_indexes_migration",
    retired_workspace_cleanup: "retired_workspace_cleanup_migration",
    ephemeral: "ephemeral_migration",
    cron_wake: "cron_wake_migration"
  ]

  @liveness_markers [
    holder_prod_unused_indexes_retired: "holder-prod-unused-indexes-retired/v1",
    wake_holder_activity_retired: "wake-holder-activity-retired/v1",
    holder_prod_agent_pending: "holder-prod-agent-pending/v1",
    health_redelivery_cycle: "harness-health-cycle-redelivery/v1",
    terminal_row_reactions: "terminal-row-reactions/v1",
    terminal_row_reaction_receipts: "terminal-row-reaction-receipts/v1",
    harness_health_recovery_schedules: "harness-health-recovery-schedules/v1",
    harness_recovery_notices: "harness-recovery-notices/v1",
    pending_recognition: "0.1.9/pending-recognition-v1",
    pending_recognition_fact_wait: "0.1.15/pending-recognition-fact-wait-v1",
    pending_recognition_data_format: "pending-recognition-data-format/v1",
    pending_recognition_failures: "pending-recognition-failures/v1",
    harklight_briefing_binding_key: "harklight-briefing-binding-key/v1",
    harklight_briefing_multi_binding: "harklight-briefing-multi-binding/v1",
    row_reaction_cancellation: "row-reaction-cancellation/v1",
    retirement_cancellation: "retirement-continuation-cancellation/v1"
  ]

  @doc false
  def snapshot(db) do
    DB.read_transaction!(db, fn txn ->
      [[stamp]] = Txn.q(txn, "SELECT shape FROM schema_stamp")

      markers =
        Map.new(@marker_tables, fn {step, table} ->
          applied? =
            case step do
              :harklight_item_identity ->
                if Application.get_env(:tightbeam, :harklight_item_id_matching, false) or
                     Application.get_env(:tightbeam, :harklight_item_id_capture, false),
                   do: table_exists?(txn, table) and Txn.q(txn, "SELECT id FROM #{table}") != [],
                   else: true

              :supervision_receipt_cancellation ->
                table_exists?(txn, table)

              :tool_call_transition ->
                ToolCalls.transition_migration_status!(txn) == :applied

              :tool_call_full_output ->
                ToolCalls.full_output_migration_status!(txn) == :applied

              :turn_events ->
                TurnEvents.migration_status!(txn) == :applied

              :sentinel_subscriptions ->
                SentinelSubscriptions.upgrade_shape(txn) == :current

              _ ->
                table_exists?(txn, table) and Txn.q(txn, "SELECT id FROM #{table}") != []
            end

          {step, applied?}
        end)

      markers =
        Map.put(
          markers,
          :effort_holder_activity_cancellation,
          Schema.effort_holder_activity_cancellation_active?(txn)
        )

      liveness_markers =
        Map.new(@liveness_markers, fn {step, marker} ->
          {step,
           table_exists?(txn, "supervision_liveness_migrations") and
             Txn.q(
               txn,
               "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1",
               [marker]
             ) == [[1]]}
        end)

      # The failure record is planned from the same state boot reads, so a
      # shape boot refuses is refused here too.
      liveness_markers =
        if table_exists?(txn, "supervision_liveness_migrations"),
          do:
            Map.put(
              liveness_markers,
              :pending_recognition_failures,
              Recognition.failure_record_state!(
                txn,
                Recognition.in_memory_owner?(db),
                @liveness_markers[:pending_recognition_failures]
              ) == :applied
            ),
          else: liveness_markers

      {:ok, toplines} = Tightbeam.Toplines.Schema.upgrade_shape(txn)

      %{
        stamp: stamp,
        markers: Map.merge(markers, liveness_markers),
        stored_shapes:
          Map.put(
            Schema.stored_upgrade_shapes(txn),
            :toplines_titles,
            toplines
          ),
        route_identifiers_rebuild?: RouteIdentifiers.rebuild_required?(txn),
        provider_accounts: provider_accounts_shape(txn),
        harness_health: harness_health_shape(txn),
        pending_recognition_data_format: recognition_data_format(txn, db, liveness_markers)
      }
    end)
  end

  @doc false
  def plan(%{stamp: stamp} = snapshot) do
    [current | supported] = Schema.guard_compatible_stamps()

    if stamp == current or stamp in supported do
      schedule =
        Schema.stamped_upgrade_steps()
        |> insert_before(:supervision_liveness, [
          {:harness_health, :bootstrap},
          {:stored_shape, :toplines_bootstrap, "standalone-toplines-v6"},
          {:marker, :terminal_decision_parity},
          {:stored_shape, :supervision_liveness_activation, :current}
        ])
        |> insert_before(:cursor_provider, [
          {:stored_shape, :health_redelivery, :cycle},
          {:marker, :health_redelivery_cycle},
          {:stored_shape, :harklight_outage_checkpoint, :current},
          {:marker, :harklight_item_identity},
          {:marker, :harklight_account_identity},
          {:marker, :harklight_pending_supersedes},
          {:stored_shape, :assignment_commit_ref_corrections, :current},
          {:stored_shape, :work_item_body, :present}
        ])
        |> insert_before(:stale_turn_settlement, [{:harness_health, :after_cannot_proceed}])
        |> insert_before(:agent_reparent, [{:marker, :sentinel_subscriptions}])
        |> insert_before(:assignment_source_replacement, [
          {:marker, :supervision_receipt_cancellation}
        ])
        |> insert_before(:notice_source_payload, [
          {:stored_shape, :assignment_parent, :current},
          {:stored_shape, :turn_chat_provenance, :current},
          {:stored_shape, :neutral_turn_trigger_source, :current},
          {:stored_shape, :notice_batch_chat_message_format, :current},
          {:marker, :terminal_row_reactions},
          {:marker, :terminal_row_reaction_receipts},
          {:stored_shape, :record_fyis, :current},
          {:harness_health, :final},
          {:marker, :harness_health_recovery_schedules},
          {:marker, :harness_recovery_notices},
          {:stored_shape, :toplines_titles, "standalone-toplines-v6"},
          {:stored_shape, :supervision_batch_delivery_guards, :current},
          {:stored_shape, :wake_retry_source_scope, :source_scoped}
        ])
        |> insert_before(:decision_request_row_schema, [
          {:marker, :wake_delivery},
          {:stored_shape, :continuation_retry_guard, :current}
        ])
        |> insert_before(:evidence_release, [
          {:marker, :hot_query_indexes},
          {:marker, :retired_workspace_cleanup},
          {:marker, :ephemeral},
          {:marker, :cron_wake},
          {:marker, :pending_recognition},
          {:marker, :pending_recognition_fact_wait},
          {:marker, :pending_recognition_data_format},
          {:marker, :pending_recognition_failures},
          {:marker, :harklight_briefing_binding_key},
          {:marker, :harklight_briefing_multi_binding},
          {:marker, :effort_holder_activity_cancellation},
          {:marker, :row_reaction_cancellation}
        ])
        |> insert_before(:session_identity, [
          {:marker, :tool_call_transition},
          {:marker, :tool_call_full_output},
          {:marker, :turn_events}
        ])
        |> insert_before(:session_custody, [
          {:stored_shape, :retirement_parent_moves, :current},
          {:marker, :retirement_cancellation}
        ])

      {^current, reversed} =
        Enum.reduce(schedule, {stamp, []}, fn
          {name, predecessor, successor}, {predecessor, selected} ->
            {successor, [step(name, :schema_stamp, predecessor, successor) | selected]}

          {:marker, name}, {stamp, selected} ->
            {stamp, [marker_step(snapshot, stamp, name) | selected]}

          {:harness_health, phase}, {stamp, selected} ->
            {stamp, [harness_health_step(snapshot, stamp, phase) | selected]}

          {:stored_shape, name, target}, {stamp, selected} ->
            {stamp, [stored_shape_step(snapshot, name, target) | selected]}

          _, state ->
            state
        end)

      selected = reversed |> Enum.reject(&is_nil/1) |> Enum.reverse()

      last =
        Enum.flat_map([:message_submitter, :running_model], fn name ->
          List.wrap(stored_shape_step(snapshot, name, :current))
        end) ++
          route_identifiers_steps(snapshot, selected) ++
          Enum.flat_map(
            [:record_events],
            fn name -> List.wrap(stored_shape_step(snapshot, name, :current)) end
          ) ++
          List.wrap(marker_step(snapshot, current, :holder_prod_agent_pending)) ++
          List.wrap(marker_step(snapshot, current, :holder_prod_unused_indexes_retired)) ++
          Enum.flat_map(
            [:compactor_model_rate_limit_source, :coordinator_operator],
            fn name -> List.wrap(stored_shape_step(snapshot, name, :current)) end
          ) ++
          List.wrap(
            stored_shape_step(
              snapshot,
              :command_execution_storage,
              :command_execution_storage_v2
            )
          ) ++
          List.wrap(marker_step(snapshot, current, :wake_holder_activity_retired)) ++
          provider_accounts_step(snapshot.provider_accounts) ++
          List.wrap(stored_shape_step(snapshot, :work_item_close_reason, :current)) ++
          List.wrap(stored_shape_step(snapshot, :turn_event_activity, :current)) ++
          List.wrap(stored_shape_step(snapshot, :turn_provider, :current)) ++
          List.wrap(stored_shape_step(snapshot, :turn_tool_coverage, :current))

      {:ok, selected ++ last}
    else
      {:error, {:unsupported_schema_stamp, stamp}}
    end
  end

  defp marker_step(_snapshot, "decision-request-row-schema-v2-019", :terminal_decision_parity),
    do: nil

  defp marker_step(snapshot, stamp, name) do
    unless Map.fetch!(snapshot.markers, name) do
      if name == :tool_call_transition, do: ToolCalls.assert_transition_predecessor!([[stamp]])

      discriminator =
        if marker = @liveness_markers[name],
          do: {"supervision_liveness_migrations", marker},
          else:
            Keyword.get(
              @marker_tables,
              name,
              "effort_holder_activity_cancellation_epoch"
            )

      step(name, {:marker, discriminator}, :missing, :present)
    end
  end

  defp stored_shape_step(snapshot, :neutral_turn_trigger_source = name, target) do
    case snapshot.stored_shapes.neutral_turn_trigger_source do
      {:legacy_rows, _source} = predecessor ->
        step(name, {:stored_shape, name}, predecessor, :neutral_rows)

      {:legacy, _source} = predecessor ->
        step(name, {:stored_shape, name}, predecessor, target)

      _ ->
        nil
    end
  end

  defp stored_shape_step(
         %{stored_shapes: %{compactor_model_rate_limit_source: :absent}},
         :compactor_model_rate_limit_source = name,
         target
       ) do
    # Boot first creates the historical model-rate-limit table. The compactor
    # migration then sees that table without its attempt key.
    step(name, {:stored_shape, name}, {:missing_columns, ["compactionAttemptKey"]}, target)
  end

  defp stored_shape_step(
         %{stored_shapes: %{turn_event_activity: :absent}},
         :turn_event_activity = name,
         target
       ) do
    # Boot first creates the turn-event table. The late activity migration
    # then sees that table without its activity column.
    step(name, {:stored_shape, name}, {:missing_columns, ["activity"]}, target)
  end

  defp stored_shape_step(
         %{stored_shapes: %{turn_tool_coverage: :absent}},
         :turn_tool_coverage = name,
         target
       ) do
    # Boot first creates the turns table. The late coverage column is then
    # added to that table.
    step(name, {:stored_shape, name}, {:missing_columns, ["toolCoverage"]}, target)
  end

  defp stored_shape_step(snapshot, :toplines_bootstrap, target) do
    if snapshot.stored_shapes.toplines_titles == :uninstalled do
      step(:toplines_bootstrap, {:stored_shape, :toplines_bootstrap}, :uninstalled, target)
    end
  end

  defp stored_shape_step(snapshot, :command_execution_storage = name, target) do
    # A database without the table gets v1 storage first, in the same phase,
    # so the rebuild always starts from v1.
    unless snapshot.stored_shapes.command_execution_storage == target do
      step(name, {:stored_shape, name}, :command_execution_storage_v1, target)
    end
  end

  defp stored_shape_step(snapshot, name, target) do
    predecessor = Map.fetch!(snapshot.stored_shapes, name)

    unless predecessor in [target, :absent, :incompatible] or
             (name == :toplines_titles and predecessor != "standalone-toplines-v5") do
      step(name, {:stored_shape, name}, predecessor, target)
    end
  end

  defp route_identifiers_steps(%{route_identifiers_rebuild?: true}, prior_steps) do
    # The cursor-provider rebuild already installs open route storage.
    if Enum.any?(prior_steps, &(&1.name == :cursor_provider)) do
      []
    else
      [step(:route_identifiers, {:stored_shape, :route_identifiers}, :restricted, :open)]
    end
  end

  defp route_identifiers_steps(%{route_identifiers_rebuild?: false}, _prior_steps), do: []

  defp insert_before(steps, migration, additions) do
    {earlier, later} = Enum.split_while(steps, &(elem(&1, 0) != migration))
    earlier ++ additions ++ later
  end

  defp step(name, selected_by, predecessor, target) do
    %{name: name, selected_by: selected_by, predecessor: predecessor, target: target}
  end

  defp harness_health_shape(txn) do
    if table_exists?(txn, "harness_health_schema_stamp") do
      case Txn.q(txn, "SELECT shape FROM harness_health_schema_stamp") do
        [[shape]] -> shape
        [] -> :unstamped_objects
      end
    else
      if Txn.q(txn, "SELECT name FROM sqlite_schema WHERE name GLOB 'harness_health_*' LIMIT 1") ==
           [],
         do: :absent,
         else: :unstamped_objects
    end
  end

  defp harness_health_step(%{harness_health: "harness-health-other-v1-019"}, _stamp, :final) do
    step(
      :harness_health,
      {:marker, "harness_health_schema_stamp"},
      "harness-health-other-v1-019",
      "harness-health-other-v2-019"
    )
  end

  defp harness_health_step(snapshot, "cannot-proceed-v1-019", phase) do
    bootstrap? = snapshot.stamp == "cannot-proceed-v1-019"

    if snapshot.harness_health in [:absent, :unstamped_objects] and
         bootstrap? == (phase == :bootstrap) do
      step(
        :harness_health,
        {:marker, "harness_health_schema_stamp"},
        snapshot.harness_health,
        "harness-health-other-v2-019"
      )
    end
  end

  defp harness_health_step(_snapshot, _stamp, _phase), do: nil

  defp recognition_data_format(txn, db, markers) do
    in_memory? = Recognition.in_memory_owner?(db)

    cond do
      markers.pending_recognition_data_format ->
        :applied

      not in_memory? and not markers.pending_recognition and
          not table_exists?(txn, "pending_recognition") ->
        # The earlier recognition migration creates the on-disk format-1
        # table before the data-format migration qualifies it.
        :format_1

      true ->
        Recognition.data_format_predecessor!(txn, in_memory?)
    end
  end

  defp provider_accounts_shape(txn) do
    if ProviderAccounts.enabled?() do
      if table_exists?(txn, "provider_account_schema_stamp") do
        ProviderAccounts.schema_stamp_status!(
          Txn.q(txn, "SELECT shape FROM provider_account_schema_stamp")
        )
      else
        :missing
      end
    else
      :disabled
    end
  end

  defp provider_accounts_step(:missing) do
    [
      step(
        :provider_accounts,
        {:marker, "provider_account_schema_stamp"},
        :missing,
        "provider-accounts-v1"
      )
    ]
  end

  defp provider_accounts_step(_shape), do: []

  defp table_exists?(txn, table) do
    Txn.q(txn, "SELECT 1 FROM sqlite_schema WHERE type='table' AND name=?1", [table]) == [[1]]
  end
end
