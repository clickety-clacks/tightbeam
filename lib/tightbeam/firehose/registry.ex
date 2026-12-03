defmodule Tightbeam.Firehose.Registry do
  @moduledoc """
  The v1 class vocabulary and its state and source-invalidation mappings.

  Observational classes intentionally have no resource mapping. Rows marked
  rebuildable name the shared query, serializer, visibility, primary refs, and
  durable version source used by rebuilds and notices. Every source-invalidation
  row names its production source and every exact allowed reference set.
  """

  @observational ~w(
    verb.accepted verb.denied rail.denied lifecycle.boot lifecycle.clean_shutdown
    decision_request.changed
    session_record_event.created
    lifecycle.dirty_exit lifecycle.takeover prod.fired
    lifecycle.terminal_credential_opened
    lifecycle.terminal_credential_suppression_activated
    lifecycle.terminal_credential_redirect_observed
    lifecycle.terminal_credential_recovery_claimed
    lifecycle.terminal_credential_recovery_outcome
    lifecycle.terminal_credential_resolved
    message.attachment_delivery.updated
  )

  @state_rows [
    {"work_item.created", "work-items", "upsert", "workItemId"},
    {"work_item.updated", "work-items", "upsert", "workItemId"},
    {"work_item.iceboxed", "work-items", "upsert", "workItemId"},
    {"work_item.reopened", "work-items", "upsert", "workItemId"},
    {"work_item.closed", "work-items", "upsert", "workItemId"},
    {"work_item.failed", "work-items", "upsert", "workItemId"},
    {"assignment.opened", "assignments", "upsert", "assignmentId"},
    {"assignment.closed", "assignments", "upsert", "assignmentId"},
    {"assignment.reopened", "assignments", "upsert", "assignmentId"},
    {"attest.filed", "attests", "upsert", "attestId"},
    {"wake.scheduled", "wakes", "upsert", "wakeId"},
    {"wake.fired", "wakes", "upsert", "wakeId"},
    {"wake.canceled", "wakes", "upsert", "wakeId"},
    {"turn.queued", "turns", "upsert", "turnSeq"},
    {"turn.started", "turns", "upsert", "turnSeq"},
    {"turn.ended", "turns", "upsert", "turnSeq"},
    {"decision_request.opened", "decision requests", "upsert", "decisionRequestId"},
    {"decision_request.updated", "decision requests", "upsert", "decisionRequestId"},
    {"decision_request.answered", "decision requests", "upsert", "decisionRequestId"},
    {"decision_request.returned", "decision requests", "upsert", "decisionRequestId"},
    {"decision_request.ruled", "decision requests", "upsert", "decisionRequestId"},
    {"decision_request.consumed", "decision requests", "upsert", "decisionRequestId"},
    {"decision_request.withdrawn", "decision requests", "upsert", "decisionRequestId"},
    {"decision_request.superseded", "decision requests", "upsert", "decisionRequestId"},
    {"session.spawned", "sessions", "upsert", "sessionKey"},
    {"session.updated", "sessions", "upsert", "sessionKey"},
    {"session.harness_changed", "sessions", "upsert", "sessionKey"},
    {"session.retired", "sessions", "upsert", "sessionKey"},
    {"role.created", "roles", "upsert", "role"},
    {"role.bound", "roles", "upsert", "role"},
    {"role.removed", "roles", "delete", "role"},
    {"user.added", "users", "upsert", "userId"},
    {"device.approved", "devices", "upsert", "deviceId"},
    {"device.denied", "devices", "upsert", "deviceId"},
    {"device.revoked", "devices", "upsert", "deviceId"},
    {"artifact.recorded", "artifacts", "upsert", "artifactId"},
    {"artifact.archived", "artifacts", "upsert", "artifactId"},
    {"artifact.released", "artifacts", "upsert", "artifactId"},
    {"artifact.custody_pinned", "artifacts", "upsert", "artifactId"},
    {"read_marker.updated", "read-markers", "upsert", "scopeKey"},
    {"message.created", "messages", "upsert", "messageId"},
    {"transition.recorded", "messages", "upsert", "messageId"},
    {"tool_call.started", "tool calls", "upsert", "toolCallId"},
    {"tool_call.ended", "tool calls", "upsert", "toolCallId"},
    {"message.segment_recorded", "turn events", "upsert", "turnEventId"},
    {"tool_call.event_recorded", "turn events", "upsert", "turnEventId"},
    {"condition_fact.filed", "condition-facts", "upsert", "factId"},
    {"critical_lease.updated", "critical-state", "upsert", "sessionKey"}
  ]

  @admin_rows [
    %{
      class: "config.updated",
      resource: "config",
      op: "upsert",
      primary_refs: ["key"],
      query: :query_config,
      serializer: :config,
      visibility: :config_visible?,
      rebuild: true,
      version_source: "admin_projection_versions"
    },
    %{
      class: "host_env.updated",
      resource: "host environment",
      op: "upsert",
      primary_refs: ["host", "harness", "name"],
      query: :query_host_environment,
      serializer: :host_environment,
      visibility: :host_environment_visible?,
      rebuild: true,
      version_source: "admin_projection_versions+host_environment_projection"
    },
    %{
      class: "host.registered",
      resource: "hosts",
      op: "upsert",
      primary_refs: ["host"],
      query: :query_host,
      serializer: :host,
      visibility: :host_visible?,
      rebuild: true,
      version_source: "admin_projection_versions"
    },
    %{
      class: "user.promoted",
      resource: "users",
      op: "upsert",
      primary_refs: ["userId"],
      query: :query_user,
      serializer: :user,
      visibility: :user_visible?,
      rebuild: true,
      version_source: "admin_projection_versions"
    },
    %{
      class: "user.demoted",
      resource: "users",
      op: "upsert",
      primary_refs: ["userId"],
      query: :query_user,
      serializer: :user,
      visibility: :user_visible?,
      rebuild: true,
      version_source: "admin_projection_versions"
    },
    %{
      class: "identity.updated",
      resource: "identity",
      op: "upsert",
      primary_refs: ["name"],
      query: :query_identity,
      serializer: :identity,
      visibility: :identity_visible?,
      rebuild: true,
      version_source: "admin_projection_versions.publication_stamp"
    },
    %{
      class: "kungfu.updated",
      resource: "kungfu",
      op: "upsert",
      primary_refs: ["name"],
      query: :query_kungfu,
      serializer: :kungfu,
      visibility: :kungfu_visible?,
      rebuild: true,
      version_source: "admin_projection_versions.publication_stamp"
    }
  ]

  @invalidation_rows [
    %{
      class: "capacity.changed",
      op: "observe",
      ref_sets: [["accountId"]],
      source: {Tightbeam.Capacity.Collector, :record},
      version_source: "capacity_observations.completedAt",
      occurred_at_source: "capacity_observations.completedAt",
      visibility: :capacity_visible?
    },
    %{
      class: "topline.created",
      op: "observe",
      ref_sets: [["toplineId"]],
      source: {Tightbeam.Toplines, "topline_created"},
      version_source: "topline_events.seq",
      occurred_at_source: "topline_events.eventAt",
      visibility: :topline_visible?
    },
    %{
      class: "topline_work_membership.linked",
      op: "observe",
      ref_sets: [["membershipId", "toplineId", "workItemId"]],
      source: {Tightbeam.Toplines, "work_linked"},
      version_source: "topline_events.seq",
      occurred_at_source: "topline_events.eventAt",
      visibility: :topline_visible?
    },
    %{
      class: "topline_work_membership.unlinked",
      op: "observe",
      ref_sets: [["membershipId", "toplineId", "workItemId"]],
      source: {Tightbeam.Toplines, "work_unlinked"},
      version_source: "topline_events.seq",
      occurred_at_source: "topline_events.eventAt",
      visibility: :topline_visible?
    },
    %{
      class: "subagent_marker.appended",
      op: "observe",
      ref_sets: [
        ["markerId", "sessionKey"],
        ["assignmentId", "markerId", "sessionKey", "workItemId"]
      ],
      source: {Tightbeam.SubagentMarkers, :insert},
      version_source: "subagent_markers.id",
      occurred_at_source: "subagent_markers.at",
      visibility: :subagent_marker_visible?
    }
  ]

  @serializers %{
    "work-items" => :work_item,
    "assignments" => :assignment,
    "attests" => :attest,
    "wakes" => :wake,
    "turns" => :turn,
    "decision requests" => :decision_request,
    "sessions" => :session,
    "roles" => :role,
    "users" => :user,
    "devices" => :device,
    "artifacts" => :artifact,
    "read-markers" => :read_marker,
    "messages" => :message,
    "tool calls" => :tool_call,
    "turn events" => :turn_event,
    "condition-facts" => :condition_fact,
    "critical-state" => :critical_state,
    "config" => :config,
    "host environment" => :host_environment,
    "hosts" => :host,
    "identity" => :identity,
    "kungfu" => :kungfu
  }

  @rows @state_rows
        |> Map.new(fn {class, resource, op, primary_ref} ->
          {class,
           %{
             class: class,
             resource: resource,
             op: op,
             primary_ref: primary_ref,
             primary_refs: [primary_ref],
             serializer: Map.fetch!(@serializers, resource)
           }}
        end)
        # Queued turns are represented by the subscribe snapshot; the ledger
        # emits their committed transition as turn.started when claimed.
        |> Map.update!("turn.queued", &Map.put(&1, :snapshot_only, true))
        |> Map.update!("user.added", fn row ->
          Map.merge(row, %{
            query: :query_user,
            visibility: :user_visible?,
            rebuild: true,
            version_source: "admin_projection_versions"
          })
        end)
        |> Map.update!("attest.filed", fn row ->
          Map.merge(row, %{
            query: :query_attest,
            visibility: :visible?,
            rebuild: true,
            version_source: "append_only"
          })
        end)
        |> Map.update!("condition_fact.filed", fn row ->
          Map.merge(row, %{
            query: :query_condition_fact,
            visibility: :visible?,
            rebuild: true,
            version_source: "append_only"
          })
        end)
        |> Map.update!("message.created", fn row ->
          row
          |> Map.merge(%{
            query: :query_message,
            visibility: :visible?,
            rebuild: true,
            version_source: "append_only"
          })
          |> Map.put(:primary_refs, ["messageId", "sessionKey"])
        end)
        |> Map.update!("transition.recorded", fn row ->
          row
          |> Map.merge(%{
            query: :query_message,
            visibility: :visible?,
            rebuild: true,
            version_source: "append_only"
          })
          |> Map.put(:primary_refs, ["messageId", "sessionKey"])
        end)
        |> then(fn rows ->
          Enum.reduce(~w(tool_call.started tool_call.ended), rows, fn class, rows ->
            Map.update!(rows, class, fn row ->
              row
              |> Map.merge(%{
                query: :query_tool_call,
                visibility: :visible?,
                rebuild: true,
                version_source: "tool_calls.rowVersion"
              })
              |> Map.put(:primary_refs, ["toolCallId", "sessionKey"])
            end)
          end)
        end)
        |> then(fn rows ->
          Enum.reduce(~w(message.segment_recorded tool_call.event_recorded), rows, fn class,
                                                                                      rows ->
            Map.update!(rows, class, fn row ->
              row
              |> Map.merge(%{
                query: :query_turn_event,
                visibility: :visible?,
                rebuild: true,
                version_source: "turn_events.immutable"
              })
              |> Map.put(:primary_refs, ["turnEventId", "sessionKey"])
            end)
          end)
        end)
        |> Map.update!("session.updated", fn row ->
          Map.merge(row, %{
            query: :query_session,
            visibility: :visible?,
            rebuild: true,
            version_source: "sessions.updatedAt"
          })
        end)
        |> Map.update!("session.harness_changed", fn row ->
          Map.merge(row, %{
            query: :query_session,
            visibility: :visible?,
            rebuild: true,
            version_source: "sessions.updatedAt"
          })
        end)
        |> Map.update!("critical_lease.updated", fn row ->
          Map.merge(row, %{
            query: :query_critical_state,
            visibility: :visible?,
            rebuild: true,
            version_source: "critical_lease.updated_at"
          })
        end)
        |> then(fn rows ->
          Enum.reduce(
            ~w(device.approved device.denied device.revoked),
            rows,
            fn class, rows ->
              Map.update!(rows, class, fn row ->
                Map.merge(row, %{
                  query: :query_device,
                  visibility: :visible?,
                  rebuild: true,
                  version_source: "device_versions"
                })
              end)
            end
          )
        end)
        |> Map.update!("read_marker.updated", fn row ->
          Map.merge(row, %{
            primary_refs: ["userId", "scopeKey"],
            query: :query_read_marker,
            visibility: :visible?,
            rebuild: true,
            version_source: "read_marker.updated_at"
          })
        end)
        |> Map.merge(
          Map.new(@admin_rows, &{&1.class, Map.put(&1, :primary_ref, hd(&1.primary_refs))})
        )

  @invalidations Map.new(@invalidation_rows, &{&1.class, &1})

  @spec rows() :: %{String.t() => map()}
  def rows, do: @rows

  @spec invalidation_rows() :: %{String.t() => map()}
  def invalidation_rows, do: @invalidations

  @spec observational_classes() :: [String.t()]
  def observational_classes, do: @observational

  @spec classes() :: [String.t()]
  def classes,
    do: Enum.sort(Map.keys(@rows) ++ Map.keys(@invalidations) ++ @observational)

  @spec fetch(String.t()) :: {:ok, map()} | :error
  def fetch(class), do: Map.fetch(@rows, class)

  @spec fetch_invalidation(String.t()) :: {:ok, map()} | :error
  def fetch_invalidation(class), do: Map.fetch(@invalidations, class)
end
