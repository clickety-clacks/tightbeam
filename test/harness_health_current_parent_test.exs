defmodule Tightbeam.HarnessHealthCurrentParentTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Gateway, HarnessHealth, Model, Org, Schema}

  test "other-harness review routes and wakes follow the current parent after a reparent" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)

    assert {:ok, []} =
             DB.query(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('owner',0,1)")

    original_parent = "original-parent"
    current_parent = "current-parent"
    child = "child"

    create_session(db, original_parent)
    create_session(db, current_parent)
    create_session(db, child, original_parent)

    reparent = Gateway.handlers(%{db: db})["session-reparent"]

    assert %{
             "session" => %{
               "originParent" => ^original_parent,
               "currentParent" => ^current_parent
             }
           } =
             reparent.(%{
               verb: "session-reparent",
               origin: "user:owner",
               principal: {:user, "owner"},
               session_key: nil,
               params: %{
                 session_key: child,
                 parent_session_key: current_parent,
                 idempotency_key: "move-child"
               }
             })

    at = System.system_time(:millisecond)

    assert {:opened, incident} =
             HarnessHealth.observe_other(db, %{
               harness: "claude",
               host: "test-host",
               source_session_key: child,
               principal: {:session, child},
               description: "provider route failed",
               evidence_mode: "exact_error",
               observed_state: "provider route failed",
               exact_observed_error: "route reset",
               exact_probe: "provider health probe",
               recovery_condition: "a normal provider turn completes",
               not_known_class_reason: "not one of the named classes",
               observed_at: at,
               accepted_at: at,
               valid_until: at + 500,
               world_status: "UNKNOWN",
               redaction_confirmed: true,
               idempotency_key: "review-after-reparent"
             })

    assert {:ok, [[0, ^current_parent, "parent", wake_id]]} =
             DB.query(
               db,
               """
               SELECT ordinal,recipient,relation,noticeWakeId
               FROM harness_health_other_routes
               WHERE incidentId=?1
               ORDER BY ordinal LIMIT 1
               """,
               [incident.id]
             )

    assert is_binary(wake_id)

    assert {:ok, [[^current_parent]]} =
             DB.query(db, "SELECT sessionKey FROM turns WHERE wakeId=?1", [wake_id])
  end

  defp create_session(db, key, spawned_by \\ nil) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: "owner",
      origin: "user:owner",
      spawned_by: spawned_by,
      archetype: "default",
      host: "test-host",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("claude-fable-5")
    })
  end
end
