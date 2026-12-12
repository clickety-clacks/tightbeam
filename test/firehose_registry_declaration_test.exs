defmodule Tightbeam.Firehose.RegistryDeclarationTest do
  use ExUnit.Case, async: true

  alias Tightbeam.Firehose.Registry
  alias Tightbeam.{StateResourceContract, StateResources, StateVisibility}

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
