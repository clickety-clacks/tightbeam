defmodule Tightbeam.SessionReparent do
  @moduledoc "Owner correction of current topology; creation and runtime rows stay immutable."

  alias Tightbeam.{DB, Idempotency, Org}
  alias Tightbeam.DB.Txn

  @table_ddl """
  CREATE TABLE session_reparent_events (
    eventSeq INTEGER PRIMARY KEY AUTOINCREMENT,
    eventId TEXT NOT NULL UNIQUE,
    ownerUserId TEXT NOT NULL,
    childSessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
    assignmentId TEXT NOT NULL REFERENCES assignments(id),
    workItemId TEXT NOT NULL REFERENCES work_items(id),
    originParentSessionKey TEXT,
    previousCurrentParentSessionKey TEXT,
    newCurrentParentSessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
    originAssignmentOpenerKind TEXT NOT NULL CHECK (originAssignmentOpenerKind IN ('user','session')),
    originAssignmentOpenerRef TEXT NOT NULL,
    previousCurrentCoordinationParentSessionKey TEXT,
    newCurrentCoordinationParentSessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
    cause TEXT NOT NULL CHECK (cause IN ('owner_topology_correction','delivery_owner_reparent')),
    principalKind TEXT NOT NULL CHECK (principalKind IN ('user','session')),
    principalRef TEXT NOT NULL,
    idempotencyKey TEXT NOT NULL,
    requestFingerprint TEXT NOT NULL,
    createdAt INTEGER NOT NULL,
    UNIQUE(ownerUserId,idempotencyKey),
    CHECK (newCurrentParentSessionKey=newCurrentCoordinationParentSessionKey),
    CHECK (
      (principalKind='user' AND cause='owner_topology_correction' AND
       principalRef='user:' || ownerUserId) OR
      (principalKind='session' AND cause='delivery_owner_reparent' AND
       substr(principalRef,1,8)='session:' AND length(principalRef)>8)
    )
  );
  """

  @indexes_and_triggers_ddl """
  CREATE INDEX session_reparent_child ON session_reparent_events(childSessionKey,eventSeq);
  CREATE INDEX session_reparent_assignment ON session_reparent_events(assignmentId,eventSeq);
  CREATE TRIGGER session_reparent_no_update BEFORE UPDATE ON session_reparent_events
  BEGIN SELECT RAISE(ABORT,'session_reparent_events is append-only'); END;
  CREATE TRIGGER session_reparent_no_delete BEFORE DELETE ON session_reparent_events
  BEGIN SELECT RAISE(ABORT,'session_reparent_events is append-only'); END;
  """

  @ddl @table_ddl <> @indexes_and_triggers_ddl

  @multi_table_ddl @table_ddl
                   |> String.replace("assignmentId TEXT NOT NULL", "assignmentId TEXT")
                   |> String.replace("workItemId TEXT NOT NULL", "workItemId TEXT")
                   |> String.replace(
                     "originAssignmentOpenerKind TEXT NOT NULL",
                     "originAssignmentOpenerKind TEXT"
                   )
                   |> String.replace(
                     "originAssignmentOpenerRef TEXT NOT NULL",
                     "originAssignmentOpenerRef TEXT"
                   )
                   |> String.replace(
                     "UNIQUE(ownerUserId,idempotencyKey),",
                     """
                     UNIQUE(ownerUserId,idempotencyKey,assignmentId),
                     CHECK ((assignmentId IS NULL AND workItemId IS NULL AND
                             originAssignmentOpenerKind IS NULL AND originAssignmentOpenerRef IS NULL) OR
                            (assignmentId IS NOT NULL AND originAssignmentOpenerKind IS NOT NULL AND
                             originAssignmentOpenerRef IS NOT NULL)),
                     """
                   )

  @doc false
  def migrate_in_txn(txn), do: Txn.exec(txn, @ddl)

  @doc false
  def upgrade_multi_in_txn(txn) do
    expected =
      Tightbeam.Schema.process_actor_table_sql("session_reparent_events", @table_ddl)
      |> stored_sql()

    replacement =
      Tightbeam.Schema.process_actor_table_sql("session_reparent_events", @multi_table_ddl)
      |> stored_sql()

    [[actual]] =
      Txn.q(
        txn,
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='session_reparent_events'"
      )

    # Earlier exact predecessor fixtures retained SQLite's original DDL
    # spacing. Compare the same token sequence before replacing the table SQL.
    unless sql_tokens(actual) == sql_tokens(expected),
      do:
        raise(Tightbeam.Schema.ShapeError,
          message: "incompatible session reparent predecessor for multi-assignment topology"
        )

    [[count]] = Txn.q(txn, "SELECT COUNT(*) FROM session_reparent_events")

    holding_ddl =
      String.replace(
        replacement,
        "CREATE TABLE session_reparent_events (",
        "CREATE TABLE session_reparent_events_custody (",
        global: false
      )

    :ok = Txn.exec(txn, holding_ddl)

    :ok =
      Txn.exec(
        txn,
        "INSERT INTO session_reparent_events_custody SELECT * FROM session_reparent_events"
      )

    [[^count]] = Txn.q(txn, "SELECT COUNT(*) FROM session_reparent_events_custody")
    :ok = Txn.exec(txn, "DROP TABLE session_reparent_events")

    # Restore the original name before dropping the holding table. Other
    # schema objects read session_reparent_events while SQLite reparses them.
    :ok = Txn.exec(txn, replacement)

    :ok =
      Txn.exec(
        txn,
        "INSERT INTO session_reparent_events SELECT * FROM session_reparent_events_custody"
      )

    [[^count]] = Txn.q(txn, "SELECT COUNT(*) FROM session_reparent_events")
    :ok = Txn.exec(txn, "DROP TABLE session_reparent_events_custody")
    :ok = Txn.exec(txn, @indexes_and_triggers_ddl)
    :ok
  end

  defp stored_sql(sql), do: sql |> String.trim() |> String.trim_trailing(";")

  defp sql_tokens(sql), do: String.replace(sql, ~r/\s+/, "")

  @doc false
  def multi_table_sql,
    do:
      Tightbeam.Schema.process_actor_table_sql("session_reparent_events", @multi_table_ddl)
      |> stored_sql()

  @doc false
  def predecessor_table_sql,
    do:
      Tightbeam.Schema.process_actor_table_sql("session_reparent_events", @table_ddl)
      |> stored_sql()

  @doc false
  def upgrade_agent_principals_in_txn(txn) do
    [[table_sql]] =
      Txn.q(
        txn,
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='session_reparent_events'"
      )

    cond do
      String.contains?(table_sql, "principalKind IN ('user','session')") and
          String.contains?(table_sql, "delivery_owner_reparent") ->
        :ok

      String.contains?(table_sql, "cause='owner_topology_correction'") and
        String.contains?(table_sql, "principalKind='user'") and
          String.contains?(table_sql, "principalRef='user:' || ownerUserId") ->
        previous_fk_violations =
          Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(session_reparent_events))

        [[count]] = Txn.q(txn, "SELECT COUNT(*) FROM session_reparent_events")

        replacement_ddl =
          String.replace(
            @table_ddl,
            "CREATE TABLE session_reparent_events (",
            "CREATE TABLE session_reparent_events_agent_v1 (",
            global: false
          )

        :ok = Txn.exec(txn, replacement_ddl)

        :ok =
          Txn.exec(
            txn,
            "INSERT INTO session_reparent_events_agent_v1 SELECT * FROM session_reparent_events"
          )

        [[^count]] = Txn.q(txn, "SELECT COUNT(*) FROM session_reparent_events_agent_v1")
        :ok = Txn.exec(txn, "DROP TABLE session_reparent_events")

        # Other tables own triggers whose SQL reads this table. Recreate the
        # original name before touching those triggers; SQLite reparses them
        # during ALTER TABLE and refuses a temporary missing reference.
        :ok = Txn.exec(txn, @table_ddl)

        :ok =
          Txn.exec(
            txn,
            "INSERT INTO session_reparent_events SELECT * FROM session_reparent_events_agent_v1"
          )

        [[^count]] = Txn.q(txn, "SELECT COUNT(*) FROM session_reparent_events")
        :ok = Txn.exec(txn, "DROP TABLE session_reparent_events_agent_v1")

        :ok = Txn.exec(txn, @indexes_and_triggers_ddl)

        [] =
          Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(session_reparent_events)) --
            previous_fk_violations

        :ok

      true ->
        raise Tightbeam.Schema.ShapeError,
          message: "incompatible session reparent principal table definition"
    end
  end

  def handle(db, %{principal: {:user, owner}, params: params}) do
    case DB.transaction(db, &apply_in_txn(&1, owner, params)) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  def handle(db, %{principal: {:session, caller}, params: params}) do
    case DB.transaction(db, &apply_agent_in_txn(&1, caller, params)) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  def handle(db, %{principal: {:process, name}, params: params}) do
    case DB.transaction(db, fn txn ->
           child = params[:session_key]
           parent = params[:parent_session_key]
           assignment = params[:assignment_id]
           key = params[:idempotency_key]

           with true <- valid_key?(key),
                true <- Enum.all?([child, parent], &(is_binary(&1) and &1 != "")),
                true <- is_nil(assignment) or (is_binary(assignment) and assignment != ""),
                [[owner]] <-
                  Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [child]) do
             fingerprint =
               :crypto.hash(
                 :sha256,
                 JSON.encode!(["process:" <> name, child, parent, assignment])
               )
               |> Base.encode16(case: :lower)

             case Idempotency.reparent_result_in_txn(txn, owner, key) do
               %{fingerprint: ^fingerprint, response: response} ->
                 response

               nil ->
                 correct_route_in_txn(txn, owner, child, parent, assignment, key, fingerprint, %{
                   kind: "process",
                   ref: "process:" <> name,
                   cause: "owner_topology_correction"
                 })

               _ ->
                 refusal("idempotency_conflict")
             end
           else
             false -> refusal("invalid_message")
             _ -> refusal("not_authorized")
           end
         end) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  def handle(_db, _call), do: refusal("user_principal_required")

  @doc false
  def apply_caller_in_txn(txn, {:user, owner}, params), do: apply_in_txn(txn, owner, params)

  def apply_caller_in_txn(txn, {:session, caller}, params),
    do: apply_agent_in_txn(txn, caller, params)

  @doc false
  def apply_in_txn(txn, owner, params) do
    child = params[:session_key]
    parent = params[:parent_session_key]
    assignment = params[:assignment_id]
    key = params[:idempotency_key]

    with true <- valid_key?(key),
         true <- Enum.all?([child, parent], &(is_binary(&1) and &1 != "")),
         true <- is_nil(assignment) or (is_binary(assignment) and assignment != "") do
      fingerprint =
        :crypto.hash(:sha256, JSON.encode!([child, parent, assignment]))
        |> Base.encode16(case: :lower)

      case Idempotency.reparent_result_in_txn(txn, owner, key) do
        %{fingerprint: ^fingerprint, response: response} ->
          response

        nil ->
          correct_route_in_txn(txn, owner, child, parent, assignment, key, fingerprint, %{
            kind: "user",
            ref: "user:" <> owner,
            cause: "owner_topology_correction"
          })

        _ ->
          refusal("idempotency_conflict")
      end
    else
      _ -> refusal("invalid_message")
    end
  end

  defp apply_agent_in_txn(txn, caller, params) do
    child = params[:session_key]
    parent = params[:parent_session_key]
    assignment = params[:assignment_id]
    key = params[:idempotency_key]

    with true <- valid_key?(key),
         true <- Enum.all?([child, parent], &(is_binary(&1) and &1 != "")),
         true <- is_nil(assignment) or (is_binary(assignment) and assignment != ""),
         {:ok, owner} <- active_caller_in_txn(txn, caller) do
      fingerprint =
        :crypto.hash(:sha256, JSON.encode!([caller, child, parent, assignment]))
        |> Base.encode16(case: :lower)

      case Idempotency.reparent_result_in_txn(txn, owner, key) do
        %{fingerprint: ^fingerprint, response: response} ->
          response

        nil ->
          correct_route_in_txn(txn, owner, child, parent, assignment, key, fingerprint, %{
            kind: "session",
            ref: "session:" <> caller,
            cause: "delivery_owner_reparent"
          })

        _ ->
          refusal("idempotency_conflict")
      end
    else
      false -> refusal("invalid_message")
      {:error, code} -> refusal(code)
    end
  end

  defp active_caller_in_txn(txn, caller) when is_binary(caller) do
    case Txn.q(txn, "SELECT ownerUserId,state FROM sessions WHERE sessionKey=?1", [caller]) do
      [[owner, _state]] -> {:ok, owner}
      _ -> {:error, "not_authorized"}
    end
  end

  defp active_caller_in_txn(_txn, _caller), do: {:error, "not_authorized"}

  defp correct_route_in_txn(txn, owner, child, parent, nil, key, fingerprint, actor),
    do: correct_topology_in_txn(txn, owner, child, parent, key, fingerprint, actor)

  defp correct_route_in_txn(txn, owner, child, parent, assignment, key, fingerprint, actor),
    do: correct_in_txn(txn, owner, child, parent, assignment, key, fingerprint, actor)

  defp correct_in_txn(txn, owner, child, parent, assignment, key, fingerprint, actor) do
    with {:ok, origin_parent} <- child_in_txn(txn, owner, child),
         :ok <- parent_in_txn(txn, owner, parent),
         {:ok, work_item, opener_kind, opener} <- assignment_in_txn(txn, owner, child, assignment),
         :ok <- acyclic(txn, parent, MapSet.new([child])) do
      previous_parent = Org.current_parent(txn, child)
      previous_coordination = current_coordination_parent(txn, assignment)

      if previous_parent == parent and previous_coordination == parent do
        refusal("no_change")
      else
        {_change, _session, response} =
          Org.mutate_session_in_txn(txn, child, fn ->
            event = "trp_" <> Tightbeam.Id.uuid4()
            at = Org.next_current_parent_event_at_in_txn(txn, child)

            response = %{
              "eventId" => event,
              "session" => %{
                "sessionKey" => child,
                "originParent" => origin_parent,
                "previousCurrentParent" => previous_parent,
                "currentParent" => parent
              },
              "assignment" => %{
                "assignmentId" => assignment,
                "workItemId" => work_item,
                "originOpenerRef" => opener,
                "previousCurrentCoordinationParentRef" => session_ref(previous_coordination),
                "currentCoordinationParentRef" => session_ref(parent)
              },
              "appliedAt" => at
            }

            Txn.q(
              txn,
              """
              INSERT INTO session_reparent_events
                (eventId,ownerUserId,childSessionKey,assignmentId,workItemId,
                 originParentSessionKey,previousCurrentParentSessionKey,newCurrentParentSessionKey,
                 originAssignmentOpenerKind,originAssignmentOpenerRef,
                 previousCurrentCoordinationParentSessionKey,newCurrentCoordinationParentSessionKey,
                 cause,principalKind,principalRef,idempotencyKey,requestFingerprint,createdAt)
              VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?8,
                ?12,?13,?14,?15,?16,?17)
              """,
              [
                event,
                owner,
                child,
                assignment,
                work_item,
                origin_parent,
                previous_parent,
                parent,
                opener_kind,
                opener,
                previous_coordination,
                actor.cause,
                actor.kind,
                actor.ref,
                key,
                fingerprint,
                at
              ]
            )

            :ok = Idempotency.put_reparent_in_txn(txn, owner, key, fingerprint, event, response)
            response
          end)

        response
      end
    else
      {:error, code} -> refusal(code)
    end
  end

  # With no assignment selector the parent correction covers the child's current
  # topology and every assignment it presently holds. A child with no held work
  # still needs an event: the parent edge is independent of assignment custody.
  defp correct_topology_in_txn(txn, owner, child, parent, key, fingerprint, actor) do
    with {:ok, origin_parent} <- child_in_txn(txn, owner, child),
         :ok <- parent_in_txn(txn, owner, parent),
         :ok <- acyclic(txn, parent, MapSet.new([child])) do
      assignments =
        Txn.q(
          txn,
          """
          SELECT id,workItemId,openedByUser,openedBySession FROM assignments
          WHERE holderKey=?1 AND state='open' ORDER BY openedAt,id
          """,
          [child]
        )

      before =
        Enum.map(assignments, fn [id, item, user, session] ->
          {kind, ref} =
            cond do
              user ->
                {"user", "user:" <> user}

              session ->
                {"session", "session:" <> session}

              true ->
                {"process", Tightbeam.Assignments.process_event_in_txn(txn, id)["principal"]}
            end

          %{
            id: id,
            item: item,
            opener_kind: kind,
            opener_ref: ref,
            previous: current_coordination_parent(txn, id)
          }
        end)

      previous_parent = Org.current_parent(txn, child)

      if previous_parent == parent and Enum.all?(before, &(&1.previous == parent)) do
        refusal("no_change")
      else
        {_change, _session, response} =
          Org.mutate_session_in_txn(txn, child, fn ->
            at = Org.next_current_parent_event_at_in_txn(txn, child)
            rows = if before == [], do: [nil], else: before

            events =
              Enum.map(rows, fn assignment ->
                event = "trp_" <> Tightbeam.Id.uuid4()

                Txn.q(
                  txn,
                  """
                  INSERT INTO session_reparent_events
                    (eventId,ownerUserId,childSessionKey,assignmentId,workItemId,
                     originParentSessionKey,previousCurrentParentSessionKey,newCurrentParentSessionKey,
                     originAssignmentOpenerKind,originAssignmentOpenerRef,
                     previousCurrentCoordinationParentSessionKey,newCurrentCoordinationParentSessionKey,
                     cause,principalKind,principalRef,idempotencyKey,requestFingerprint,createdAt)
                  VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?8,
                    ?12,?13,?14,?15,?16,?17)
                  """,
                  [
                    event,
                    owner,
                    child,
                    assignment && assignment.id,
                    assignment && assignment.item,
                    origin_parent,
                    previous_parent,
                    parent,
                    assignment && assignment.opener_kind,
                    assignment && assignment.opener_ref,
                    assignment && assignment.previous,
                    actor.cause,
                    actor.kind,
                    actor.ref,
                    key,
                    fingerprint,
                    at
                  ]
                )

                %{
                  "eventId" => event,
                  "assignmentId" => assignment && assignment.id,
                  "workItemId" => assignment && assignment.item,
                  "originOpenerRef" => assignment && assignment.opener_ref,
                  "previousCurrentCoordinationParentRef" =>
                    assignment && session_ref(assignment.previous),
                  "currentCoordinationParentRef" => assignment && session_ref(parent)
                }
              end)

            response = %{
              "eventId" => hd(events)["eventId"],
              "session" => %{
                "sessionKey" => child,
                "originParent" => origin_parent,
                "previousCurrentParent" => previous_parent,
                "currentParent" => parent
              },
              "assignments" => if(before == [], do: [], else: events),
              "appliedAt" => at
            }

            :ok =
              Idempotency.put_reparent_in_txn(
                txn,
                owner,
                key,
                fingerprint,
                hd(events)["eventId"],
                response
              )

            response
          end)

        response
      end
    else
      {:error, code} -> refusal(code)
    end
  end

  defp child_in_txn(txn, owner, child) do
    case Txn.q(
           txn,
           "SELECT ownerUserId,kind,isBuiltIn,state,spawnedBy FROM sessions WHERE sessionKey=?1",
           [child]
         ) do
      [[^owner, "custom", 0, "active", origin]] ->
        if child == Org.personal_session_key(owner),
          do: {:error, "unsupported_session"},
          else: {:ok, origin}

      [[^owner, _, _, _, _]] ->
        {:error, "unsupported_session"}

      _ ->
        {:error, "not_authorized"}
    end
  end

  defp parent_in_txn(txn, owner, parent) do
    case Txn.q(txn, "SELECT ownerUserId,state FROM sessions WHERE sessionKey=?1", [parent]) do
      [[^owner, "active"]] -> :ok
      [[^owner, _]] -> {:error, "session_retired"}
      _ -> {:error, "not_authorized"}
    end
  end

  defp assignment_in_txn(txn, owner, child, assignment) do
    case Txn.q(
           txn,
           """
           SELECT a.holderKey,a.state,a.workItemId,w.ownerUserId,w.state,a.openedByUser,a.openedBySession
           FROM assignments a LEFT JOIN work_items w ON w.id=a.workItemId WHERE a.id=?1
           """,
           [assignment]
         ) do
      [[^child, "open", item, ^owner, "open", user, session]] ->
        case Txn.q(
               txn,
               "SELECT id FROM assignments WHERE holderKey=?1 AND state='open' ORDER BY id",
               [child]
             ) do
          [[^assignment]] ->
            {kind, ref} =
              cond do
                user ->
                  {"user", "user:" <> user}

                session ->
                  {"session", "session:" <> session}

                true ->
                  principal =
                    Tightbeam.Assignments.process_event_in_txn(txn, assignment)["principal"]

                  {"process", principal}
              end

            {:ok, item, kind, ref}

          _ ->
            {:error, "multiple_open_assignments"}
        end

      _ ->
        {:error, "not_authorized"}
    end
  end

  defp acyclic(_txn, nil, _seen), do: :ok

  defp acyclic(txn, key, seen) do
    if MapSet.member?(seen, key),
      do: {:error, "cycle_detected"},
      else: acyclic(txn, Org.topology_parent(txn, key), MapSet.put(seen, key))
  end

  def current_coordination_parent(db, assignment) do
    case DB.query(
           db,
           """
           SELECT newCurrentCoordinationParentSessionKey FROM session_reparent_events
           WHERE assignmentId=?1 ORDER BY eventSeq DESC LIMIT 1
           """,
           [assignment]
         ) do
      {:ok, [[parent]]} -> parent
      {:ok, []} -> nil
    end
  end

  def current_coordination_ref(db, assignment),
    do: session_ref(current_coordination_parent(db, assignment))

  # The CLI execution map reads every assignment. Resolve their latest events
  # in one pass, using the same eventSeq order as current_coordination_parent/2.
  def current_coordination_refs(db) do
    {:ok, rows} =
      DB.query(db, """
      SELECT assignmentId, newCurrentCoordinationParentSessionKey
      FROM session_reparent_events
      WHERE eventSeq IN (SELECT MAX(eventSeq) FROM session_reparent_events GROUP BY assignmentId)
      """)

    Map.new(rows, fn [id, key] -> {id, session_ref(key)} end)
  end

  def timeline(db, work_item) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT eventSeq,eventId,createdAt,principalRef,cause,childSessionKey,assignmentId,
          previousCurrentParentSessionKey,newCurrentParentSessionKey,
          previousCurrentCoordinationParentSessionKey,newCurrentCoordinationParentSessionKey
        FROM session_reparent_events WHERE workItemId=?1 ORDER BY eventSeq
        """,
        [work_item]
      )

    Enum.map(rows, fn [
                        seq,
                        id,
                        at,
                        principal,
                        cause,
                        child,
                        assignment,
                        previous,
                        parent,
                        previous_coord,
                        coord
                      ] ->
      %{
        type: "session_reparent",
        id: id,
        at: at,
        seqTiebreak: seq,
        principal: principal,
        cause: cause,
        sessionKey: child,
        assignmentId: assignment,
        previousCurrentParent: previous,
        currentParent: parent,
        previousCurrentCoordinationParentRef: session_ref(previous_coord),
        currentCoordinationParentRef: session_ref(coord)
      }
    end)
  end

  defp valid_key?(key),
    do: is_binary(key) and String.trim(key) != "" and String.length(key) <= 200

  defp session_ref(nil), do: nil
  defp session_ref(key), do: "session:" <> key

  defp refusal(code), do: %{ok: false, code: code, message: code}
end
