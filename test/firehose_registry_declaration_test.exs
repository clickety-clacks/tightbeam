defmodule Tightbeam.Firehose.RegistryDeclarationTest do
  use ExUnit.Case, async: true

  alias Tightbeam.Firehose.Registry
  alias Tightbeam.{StateResourceContract, StateResources, StateVisibility}

  # The hand-kept construction the declaration replaced, exactly as it was.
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

  @replaced_rows @state_rows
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
                   Enum.reduce(
                     ~w(message.segment_recorded tool_call.event_recorded),
                     rows,
                     fn class, rows ->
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
                     end
                   )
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
                   Map.new(
                     @admin_rows,
                     &{&1.class, Map.put(&1, :primary_ref, hd(&1.primary_refs))}
                   )
                 )

  test "the derived change-stream rows equal the rows they replaced, entry by entry" do
    rows = Registry.rows()
    assert Enum.sort(Map.keys(rows)) == Enum.sort(Map.keys(@replaced_rows))

    for {class, row} <- @replaced_rows do
      assert {class, rows[class]} == {class, row}
    end

    assert rows == @replaced_rows
  end

  test "every function a row names exists with the arity its caller uses" do
    Code.ensure_loaded!(StateResources)
    Code.ensure_loaded!(StateVisibility)

    # The rebuild module calls each query by hand; its compiled imports record
    # the arity it calls.
    {:ok, {_module, [imports: imports]}} =
      :beam_lib.chunks(:code.which(Tightbeam.Firehose.Rebuild), [:imports])

    visibility_calls =
      Enum.filter(imports, &match?({StateVisibility, _name, _arity}, &1)) ++
        local_calls(StateVisibility)

    not_called =
      for {class, row} <- Registry.rows(), row[:rebuild] do
        # Each arity a caller uses: the rebuild module calls the shared check,
        # and StateVisibility calls its per-resource admin predicates itself.
        arities =
          for {StateVisibility, name, arity} <- visibility_calls,
              name == row.visibility,
              do: arity

        assert arities != [], "#{class}: no caller uses StateVisibility.#{row.visibility}"

        for arity <- arities do
          assert function_exported?(StateVisibility, row.visibility, arity),
                 "#{class}: StateVisibility.#{row.visibility}/#{arity} does not exist"
        end

        case for({StateResources, name, arity} <- imports, name == row.query, do: arity) do
          [] ->
            assert function_exported?(StateResources, row.query, 2),
                   "#{class}: StateResources.#{row.query}/2 does not exist"

            {class, row.query}

          arities ->
            for arity <- arities do
              assert function_exported?(StateResources, row.query, arity),
                     "#{class}: StateResources.#{row.query}/#{arity} does not exist"
            end

            nil
        end
      end

    # Known, kept as found: these rows name the shared detail query, while the
    # rebuild module calls a rebuild-specific one (query_tool_call_for_rebuild,
    # query_turn_event_for_rebuild).
    assert Enum.sort(Enum.reject(not_called, &is_nil/1)) == [
             {"message.segment_recorded", :query_turn_event},
             {"tool_call.ended", :query_tool_call},
             {"tool_call.event_recorded", :query_turn_event},
             {"tool_call.started", :query_tool_call}
           ]

    # The publisher applies the serializer to one payload.
    for {class, row} <- Registry.rows() do
      assert function_exported?(StateResources, row.serializer, 1),
             "#{class}: StateResources.#{row.serializer}/1 does not exist"
    end
  end

  @valid %{
    "version" => 1,
    "resources" => %{
      "sessions" => %{
        "itemName" => "sessions",
        "serializer" => "session",
        "primaryRefs" => ["sessionKey"],
        "classes" => %{
          "session.spawned" => %{"op" => "upsert"},
          "session.updated" => %{
            "op" => "upsert",
            "rebuild" => %{
              "query" => "query_session",
              "visibility" => "visible?",
              "versionSource" => "sessions.updatedAt"
            }
          }
        }
      },
      "read-markers" => %{
        "itemName" => "read markers",
        "serializer" => "read_marker",
        "primaryRefs" => ["userId", "scopeKey"],
        "primaryRef" => "scopeKey",
        "rebuild" => %{
          "query" => "query_read_marker",
          "visibility" => "visible?",
          "versionSource" => "read_marker.updated_at"
        },
        "classes" => %{"read_marker.updated" => %{"op" => "upsert", "snapshotOnly" => true}}
      }
    }
  }

  test "a declaration derives one row per class, with resource and class fields" do
    assert {:ok, resources} = parse(@valid)

    assert StateResourceContract.change_rows(resources) == %{
             "session.spawned" => %{
               class: "session.spawned",
               resource: "sessions",
               op: "upsert",
               primary_ref: "sessionKey",
               primary_refs: ["sessionKey"],
               serializer: :session
             },
             "session.updated" => %{
               class: "session.updated",
               resource: "sessions",
               op: "upsert",
               primary_ref: "sessionKey",
               primary_refs: ["sessionKey"],
               serializer: :session,
               query: :query_session,
               visibility: :visible?,
               rebuild: true,
               version_source: "sessions.updatedAt"
             },
             "read_marker.updated" => %{
               class: "read_marker.updated",
               resource: "read-markers",
               op: "upsert",
               primary_ref: "scopeKey",
               primary_refs: ["userId", "scopeKey"],
               serializer: :read_marker,
               snapshot_only: true,
               query: :query_read_marker,
               visibility: :visible?,
               rebuild: true,
               version_source: "read_marker.updated_at"
             }
           }
  end

  test "a change-stream declaration the reader does not understand is refused and named" do
    sessions = ["resources", "sessions"]
    spawned = sessions ++ ["classes", "session.spawned"]
    markers = ["resources", "read-markers"]

    for {change, reason} <- [
          {&update_in(&1, sessions, fn spec -> Map.delete(spec, "serializer") end),
           "sessions: missing field(s) serializer"},
          {&put_in(&1, sessions ++ ["serializer"], "Session"),
           ~s("Session" is not a function name)},
          {&put_in(&1, sessions ++ ["primaryRefs"], []),
           "sessions.primaryRefs: name at least one"},
          {&put_in(&1, sessions ++ ["primaryRef"], "userId"),
           ~s(sessions.primaryRef: "userId" is not one of its primaryRefs)},
          {&put_in(&1, sessions ++ ["classes"], %{}),
           "sessions.classes: expected a non-empty object"},
          {&update_in(&1, sessions, fn spec -> Map.delete(spec, "classes") end),
           "sessions: serializer, primaryRefs without classes"},
          {&put_in(&1, spawned ++ ["op"], "replace"), "session.spawned.op: expected one of"},
          {&put_in(&1, spawned ++ ["snapshotOnly"], false),
           "snapshotOnly: expected true, or omit it"},
          {&put_in(&1, spawned ++ ["snapshotOnly"], nil),
           "snapshotOnly: expected true, or omit it"},
          {&put_in(&1, spawned ++ ["extra"], 1), "unknown field(s) extra"},
          {&put_in(&1, sessions ++ ["classes", "Session Spawned"], %{"op" => "upsert"}),
           "not a change-stream class name"},
          {&put_in(&1, markers ++ ["classes", "session.spawned"], %{"op" => "upsert"}),
           ~s(["session.spawned"] used as a change-stream class more than once)},
          {&put_in(&1, markers ++ ["classes", "read_marker.updated", "rebuild"], %{
             "query" => "q",
             "visibility" => "visible?",
             "versionSource" => "x"
           }), "rebuild: its resource already declares rebuild"},
          {&update_in(&1, markers ++ ["rebuild"], fn spec -> Map.delete(spec, "versionSource") end),
           "read-markers.rebuild: missing field(s) versionSource"},
          {&put_in(&1, markers ++ ["rebuild", "versionSource"], "two words"),
           "is not a version source name"}
        ] do
      assert {:error, message} = parse(change.(@valid))
      assert message =~ reason
    end
  end

  # The module's calls to its own functions, read from its compiled code.
  defp local_calls(module) do
    {:beam_file, ^module, _exports, _attributes, _info, functions} =
      :beam_disasm.file(:code.which(module))

    for {:function, _name, _arity, _entry, instructions} <- functions,
        instruction <- instructions,
        call <- calls(instruction, module),
        uniq: true,
        do: call
  end

  defp calls({module, name, arity} = call, module) when is_atom(name) and is_integer(arity),
    do: [call]

  defp calls(term, module) when is_tuple(term),
    do: term |> Tuple.to_list() |> Enum.flat_map(&calls(&1, module))

  defp calls(term, module) when is_list(term), do: Enum.flat_map(term, &calls(&1, module))
  defp calls(_term, _module), do: []

  defp parse(document), do: document |> JSON.encode!() |> StateResourceContract.parse()
end
