defmodule Tightbeam.Schema.UpgradeRegistry do
  @moduledoc """
  Declares database upgrade transitions and derives the initial admission order.

  New steps advance the global stamp by default. A step conditional on a flag
  or an optional component declares a named domain and explains the condition.
  An unconditional step may use a named domain when the previous release starts
  on the target and the declaration explains why the domain is independent.
  Registered transitions in each domain form one chain from a declared root.
  A transformation names a callback supplied by the module that runs the phase.

  Each step declares how the previous release behaves on its target. That is
  documentation for rollback review and does not affect boot.

  Legacy edges describe the stamp transitions that boot already performs.
  Their endpoint ranks preserve the historical admission order. An intermediate
  stamp may be reached during boot without being admitted as a starting point.
  """

  @component_roots %{
    pending_recognition: :format_1,
    holder_prod_agent_pending: :missing,
    harklight_briefing_storage: :request_key,
    command_execution_storage: :missing_objects,
    harness_process_storage: :missing_objects,
    wake_storage: :missing_objects
  }
  @steps [
    %{
      id: :holder_prod_agent_pending,
      domain: :holder_prod_agent_pending,
      domain_reason:
        "An additive pending-creator index makes agent eligibility independent of wake history size; previous releases ignore it.",
      predecessor: :missing,
      target: :present,
      phase: :holder_prod_agent_pending_storage,
      transformation: :install_agent_pending_index_v1,
      previous_release:
        {:starts,
         "+5741 and +5993 ignore the new index and marker; existing storage, global stamp and quiet-wake predicate remain unchanged. Rollback resumes their previous per-assignment prod policy."}
    },
    %{
      id: :holder_prod_unused_indexes_retired,
      domain: :holder_prod_agent_pending,
      domain_reason:
        "Agent-level eligibility has no readers for the three historical wake indexes.",
      predecessor: :present,
      target: :unused_indexes_retired,
      phase: :holder_prod_agent_pending_storage,
      transformation: :retire_unused_indexes_v1,
      previous_release:
        {:starts,
         "Candidate predecessors recreate the historical indexes during boot before their first prodder query; published predecessors do not reference them. No data or global stamp changes."}
    },
    %{
      id: :pending_recognition_data_format,
      domain: :pending_recognition,
      domain_reason: "The private in-memory owner can already have format 2 from bootstrap.",
      predecessor: :format_1,
      target: "pending-recognition-data-format/v1",
      phase: :recognition_data_format,
      transformation: :apply_data_format_upgrade,
      previous_release:
        {:starts, "The previous release marks a pending new-format row failed after five reads."}
    },
    %{
      id: :pending_recognition_failures,
      domain: :pending_recognition,
      # A companion table beside the recognition rows. It leaves the previous
      # release able to start, so it extends the recognition domain rather
      # than the global stamp.
      domain_reason:
        "The failure record is a companion table of the recognition rows and is created whenever they exist.",
      predecessor: "pending-recognition-data-format/v1",
      target: "pending-recognition-failures/v1",
      phase: :recognition_data_format,
      transformation: :apply_failure_record_upgrade,
      previous_release:
        {:starts,
         "The previous release ignores the table. Its deletes of recognition rows cascade to their failure records; rows it fails keep the last record this build wrote."}
    },
    %{
      id: :harklight_briefing_binding_key,
      domain: :harklight_briefing_storage,
      domain_reason: "The additive binding key retains the existing request primary key.",
      predecessor: :request_key,
      target: "harklight-briefing-binding-key/v1",
      phase: :harklight_briefing_storage,
      transformation: :apply_binding_key_upgrade,
      previous_release:
        {:starts,
         "The previous release reads by requestId and can still upsert it. Its inserts receive the legacy binding key by default."}
    },
    %{
      id: :harklight_briefing_multi_binding,
      domain: :harklight_briefing_storage,
      domain_reason:
        "The rebuild changes only the briefing ledger key; the previous release already reads and writes it by request and binding.",
      predecessor: "harklight-briefing-binding-key/v1",
      target: "harklight-briefing-multi-binding/v1",
      phase: :harklight_briefing_storage,
      transformation: :apply_multi_binding_upgrade,
      previous_release:
        {:starts,
         "+7322 reads, updates and inserts briefings by request and binding, settles each binding's send and Chat thread, and does not recreate request-only uniqueness. It admits a second binding only with its flag on. Releases before +7322 upsert by requestId alone and are not supported on this table."}
    },
    %{
      id: :command_execution_storage_v1,
      domain: :command_execution_storage,
      domain_reason:
        "Command execution storage already exists independently of the global stamp.",
      predecessor: :missing_objects,
      target: :command_execution_storage_v1,
      phase: :command_execution_storage,
      transformation: :install_v1,
      previous_release:
        {:starts,
         "The previous release recognizes the same tables and indexes and its idempotent creates leave them intact."}
    },
    %{
      id: :command_execution_storage_v2,
      domain: :command_execution_storage,
      domain_reason:
        "A rebuild of the independently registered command execution table that relaxes assignmentId to nullable and adds two nullable JSON columns.",
      predecessor: :command_execution_storage_v1,
      target: :command_execution_storage_v2,
      phase: :command_execution_storage,
      transformation: :install_v2,
      previous_release:
        {:starts,
         "The previous release finds the same table and both indexes, selects named columns only and ignores the two new columns. It never writes a null assignmentId. Its file-receipt reconciler finds no receipt files at the absolute placeholder paths of a witnessed row, so it can report an unresolved witnessed row as prepared but never records a terminal result for it."}
    },
    %{
      id: :harness_process_storage_v1,
      domain: :harness_process_storage,
      domain_reason: "Process storage already exists independently of the global stamp.",
      predecessor: :missing_objects,
      target: :harness_process_storage_v1,
      phase: :harness_process_storage,
      transformation: :install_harness_process_storage_v1,
      previous_release:
        {:starts,
         "The previous release recognizes the same tables and indexes and reconciles existing launch and park records."}
    },
    %{
      id: :wake_messages_v1,
      domain: :wake_storage,
      domain_reason:
        "Wake message storage adds empty companion tables without changing wake rows.",
      predecessor: :missing_objects,
      target: :wake_messages_v1,
      phase: :wake_storage,
      transformation: :install_wake_messages_v1,
      previous_release:
        {:starts,
         "The previous release ignores the new tables and continues to use inline wake payloads while compact writes are off and no compact rows exist."}
    },
    %{
      id: :wake_triggers_v1,
      domain: :wake_storage,
      domain_reason:
        "Wake trigger storage adds an empty companion table without changing wake rows.",
      predecessor: :wake_messages_v1,
      target: :wake_triggers_v1,
      phase: :wake_storage,
      transformation: :install_wake_triggers_v1,
      previous_release:
        {:starts,
         "The previous release ignores the companion table and continues to use inline triggers while no compact trigger rows exist. Payload rollback still follows its own compatibility boundary."}
    },
    %{
      id: :wake_holder_activity_v1,
      domain: :wake_storage,
      domain_reason: "Wake activity indexing adds an ordered lookup without rewriting wake rows.",
      predecessor: :wake_triggers_v1,
      target: :wake_holder_activity_v1,
      phase: :wake_storage,
      transformation: :install_wake_holder_activity_v1,
      previous_release:
        {:starts,
         "The previous release tolerates the extra index. Existing wake payload and trigger compatibility boundaries still apply."}
    },
    %{
      id: :wake_holder_activity_retired_v1,
      domain: :wake_storage,
      domain_reason: "Agent-level prod eligibility removes the activity index's last reader.",
      predecessor: :wake_holder_activity_v1,
      target: :wake_holder_activity_retired_v1,
      phase: :wake_storage,
      transformation: :retire_wake_holder_activity_v1,
      previous_release:
        {:starts,
         "The trigger-bridge predecessor recreates its expected index on boot; earlier packages ignore its absence. No wake rows, trigger layout or global stamp are changed."}
    },
    %{
      id: :cron_wake_jobs_v1,
      domain: :wake_storage,
      domain_reason: "Recurring wake job storage adds an empty table and its due index.",
      predecessor: :wake_holder_activity_retired_v1,
      target: :cron_wake_jobs_v1,
      phase: :wake_storage,
      transformation: :install_cron_wake_jobs_v1,
      previous_release:
        {:starts,
         "The previous release ignores the new table and continues operating inline recurring wakes while no compact cron roots exist."}
    }
  ]

  @doc false
  def assemble!(legacy_edges, boot_phases, steps \\ @steps) do
    [current | _] = legacy_admission = admission(legacy_edges)
    ordered = order!(steps, Map.put(@component_roots, :global, current))

    Enum.each(ordered, fn step ->
      unless step.phase in boot_phases do
        raise ArgumentError, "upgrade phase #{inspect(step.phase)} has no boot dispatch"
      end
    end)

    legacy_stamps =
      for {_id, predecessor, target, _ranks} <- legacy_edges,
          stamp <- [predecessor, target],
          into: MapSet.new(),
          do: stamp

    new_global_targets =
      for %{domain: :global, target: target} <- ordered do
        if MapSet.member?(legacy_stamps, target) do
          raise ArgumentError, "registered global target reuses legacy stamp #{inspect(target)}"
        end

        target
      end

    %{
      admission: Enum.reverse(new_global_targets, legacy_admission),
      phases: Enum.group_by(ordered, & &1.phase)
    }
  end

  @doc false
  def order!(steps, roots) do
    steps = Enum.map(steps, &Map.put_new(&1, :domain, :global))
    require_unique!(steps, & &1.id, "duplicate upgrade step ID")

    steps
    |> Enum.group_by(& &1.domain)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {domain, chain} ->
      Enum.each(chain, &validate_step!/1)
      require_unique!(chain, & &1.predecessor, "fork in upgrade domain #{domain}")

      root =
        Map.get_lazy(roots, domain, fn ->
          raise ArgumentError, "missing root predecessor for upgrade domain #{domain}"
        end)

      by_predecessor = Map.new(chain, &{&1.predecessor, &1})
      order_chain!(root, by_predecessor, MapSet.new(), [])
    end)
  end

  defp order_chain!(stamp, remaining, visited, ordered) do
    if MapSet.member?(visited, stamp) do
      raise ArgumentError, "cycle in upgrade chain at #{inspect(stamp)}"
    end

    case Map.pop(remaining, stamp) do
      {nil, remaining} when map_size(remaining) == 0 ->
        Enum.reverse(ordered)

      {nil, _remaining} ->
        raise ArgumentError, "unreachable upgrade predecessor after #{inspect(stamp)}"

      {step, rest} ->
        order_chain!(step.target, rest, MapSet.put(visited, stamp), [step | ordered])
    end
  end

  defp require_unique!(steps, key, message) do
    if length(Enum.uniq_by(steps, key)) != length(steps), do: raise(ArgumentError, message)
  end

  defp validate_step!(
         %{
           id: id,
           domain: domain,
           predecessor: predecessor,
           target: target,
           phase: phase,
           transformation: transformation,
           previous_release: previous_release
         } = step
       )
       when is_atom(id) and not is_nil(id) and is_atom(domain) and not is_nil(domain) and
              not is_nil(predecessor) and not is_nil(target) and is_atom(phase) and
              not is_nil(phase) and is_atom(transformation) and not is_nil(transformation) do
    validate_domain!(step)
    validate_previous_release!(domain, previous_release)
  end

  defp validate_step!(step),
    do: raise(ArgumentError, "invalid registered upgrade step: #{inspect(step)}")

  defp validate_domain!(%{domain: :global, predecessor: predecessor, target: target})
       when is_binary(predecessor) and is_binary(target),
       do: :ok

  defp validate_domain!(
         %{domain: domain, domain_reason: reason, previous_release: {:starts, _}} = step
       )
       when domain != :global and not is_map_key(step, :conditional_on),
       do: require_description!(reason)

  defp validate_domain!(%{
         domain: domain,
         conditional_on: {kind, condition},
         domain_reason: reason
       })
       when domain != :global and kind in [:flag, :component] and is_atom(condition) and
              not is_nil(condition),
       do: require_description!(reason)

  defp validate_domain!(%{id: id}) do
    raise ArgumentError, "upgrade step #{id} requires global stamps or a qualifying named domain"
  end

  defp validate_previous_release!(_domain, :refuses_to_start), do: :ok

  defp validate_previous_release!(domain, {:starts, description}) when domain != :global,
    do: require_description!(description)

  defp validate_previous_release!(_domain, _behaviour) do
    raise ArgumentError, "upgrade step requires previous release behaviour"
  end

  defp require_description!(description) do
    unless is_binary(description) and String.trim(description) != "" do
      raise ArgumentError, "upgrade declaration requires a description"
    end
  end

  @doc false
  def admission(legacy_edges) do
    legacy_edges
    |> Enum.flat_map(fn {_id, predecessor, target, {predecessor_rank, target_rank}} ->
      [{predecessor_rank, predecessor}, {target_rank, target}]
    end)
    |> Enum.filter(fn {rank, _stamp} -> is_integer(rank) end)
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
  end
end
