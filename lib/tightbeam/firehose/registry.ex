defmodule Tightbeam.Firehose.Registry do
  @moduledoc """
  The v1 class vocabulary and its state and source-invalidation mappings.

  Observational classes intentionally have no resource mapping. State rows are
  derived from the state resource declaration (`priv/state_resources.json`);
  rows marked rebuildable name the shared query, serializer, visibility,
  primary refs, and durable version source used by rebuilds and notices. Every source-invalidation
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
    message.attachment_delivery.updated breathing.changed assignment.changed
  )

  @invalidation_rows [
    %{
      class: "accounts.verified_groups.changed",
      op: "observe",
      ref_sets: [[]],
      source: {Tightbeam.VerifiedAccountGroups, :transaction},
      version_source: "membership transaction commit observation time",
      occurred_at_source: "membership transaction commit observation time",
      visibility: :capacity_visible?
    },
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

  # Each state class's row is derived from the state resource declaration
  # (priv/state_resources.json), read by Tightbeam.StateResourceContract.
  @rows Tightbeam.StateResourceContract.change_rows()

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
