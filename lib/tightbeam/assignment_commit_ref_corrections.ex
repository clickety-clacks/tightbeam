defmodule Tightbeam.AssignmentCommitRefCorrections do
  @moduledoc """
  Append-only canonical commit-ref corrections for closed historical assignments.

  A correction is not an attest and never changes assignment lifecycle state. It
  records who supplied a replacement canonical reference, why, the immutable
  evidence row supporting it, and whether Tightbeam verified the exact branch
  or tag that contained the commit. An unverified correction keeps the
  requested refs and has a nil `verifiedAt`.
  """

  require Logger

  alias Tightbeam.{DB, ErrorDiagnostic, Placement, WorkItemSummary}
  alias Tightbeam.DB.Txn
  alias Tightbeam.Harness.Support

  @cause "historical_canonical_commitref_correction"

  @ddl """
  CREATE TABLE IF NOT EXISTS assignment_commit_ref_corrections (
    id                 TEXT PRIMARY KEY,
    assignmentId       TEXT NOT NULL UNIQUE REFERENCES assignments(id),
    commitRefs         TEXT NOT NULL CHECK (json_valid(commitRefs) AND json_type(commitRefs) = 'array'),
    reason             TEXT NOT NULL CHECK (length(trim(reason)) BETWEEN 1 AND 4000),
    evidenceArtifactId TEXT NOT NULL REFERENCES artifacts(artifactId),
    actorKind          TEXT NOT NULL CHECK (actorKind IN ('user','session')),
    actorRef           TEXT NOT NULL,
    cause              TEXT NOT NULL CHECK (cause = '#{@cause}'),
    idempotencyKey     TEXT NOT NULL CHECK (length(trim(idempotencyKey)) BETWEEN 1 AND 200),
    requestFingerprint TEXT NOT NULL CHECK (length(requestFingerprint) = 64),
    verifiedAt         INTEGER,
    createdAt          INTEGER NOT NULL,
    UNIQUE (actorKind, actorRef, idempotencyKey)
  );
  """

  @index_ddl "CREATE INDEX IF NOT EXISTS assignment_commit_ref_corrections_assignment " <>
               "ON assignment_commit_ref_corrections (assignmentId, createdAt, id)"

  @legacy_ddl """
  CREATE TABLE assignment_commit_ref_corrections_unverified_v1 (
    id                 TEXT PRIMARY KEY,
    assignmentId       TEXT NOT NULL UNIQUE REFERENCES assignments(id),
    commitRefs         TEXT NOT NULL CHECK (json_valid(commitRefs) AND json_type(commitRefs) = 'array'),
    reason             TEXT NOT NULL CHECK (length(trim(reason)) BETWEEN 1 AND 4000),
    evidenceArtifactId TEXT NOT NULL REFERENCES artifacts(artifactId),
    actorKind          TEXT NOT NULL CHECK (actorKind IN ('user','session')),
    actorRef           TEXT NOT NULL,
    cause              TEXT NOT NULL CHECK (cause = '#{@cause}'),
    idempotencyKey     TEXT NOT NULL CHECK (length(trim(idempotencyKey)) BETWEEN 1 AND 200),
    requestFingerprint TEXT NOT NULL CHECK (length(requestFingerprint) = 64),
    verifiedAt         INTEGER,
    createdAt          INTEGER NOT NULL,
    UNIQUE (actorKind, actorRef, idempotencyKey)
  )
  """

  @column_shape [
    {"id", "TEXT", 0, 1},
    {"assignmentId", "TEXT", 1, 0},
    {"commitRefs", "TEXT", 1, 0},
    {"reason", "TEXT", 1, 0},
    {"evidenceArtifactId", "TEXT", 1, 0},
    {"actorKind", "TEXT", 1, 0},
    {"actorRef", "TEXT", 1, 0},
    {"cause", "TEXT", 1, 0},
    {"idempotencyKey", "TEXT", 1, 0},
    {"requestFingerprint", "TEXT", 1, 0},
    {"verifiedAt", "INTEGER", 0, 0},
    {"createdAt", "INTEGER", 1, 0}
  ]

  @spec ensure_schema(DB.server()) :: :ok | {:error, term()}
  def ensure_schema(db \\ Tightbeam.DB) do
    case DB.transaction(db, fn txn ->
           :ok = Txn.exec(txn, @ddl)
           :ok = ensure_nullable_verified_at(txn)
           :ok = Txn.exec(txn, @index_ddl)
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  @doc false
  def __handle__(db, "assignment-commitref-correct", call), do: correct(db, call)

  @doc "List immutable corrections for one assignment in deterministic order."
  def list(db, assignment_id), do: Map.get(list_many(db, [assignment_id]), assignment_id, [])

  @doc false
  def list_many(db, assignment_ids) do
    db
    |> correction_rows(assignment_ids)
    |> Enum.map(&correction/1)
    |> Enum.group_by(& &1.assignmentId)
  end

  @doc false
  def list_many_for_aggregate(db, assignment_ids) do
    db
    |> correction_rows(assignment_ids)
    |> Enum.group_by(
      fn [_, assignment_id | _] -> assignment_id end,
      fn [_, _, commit_refs | _] = row ->
        case JSON.decode(commit_refs) do
          {:ok, refs} ->
            {:ok, correction(row, refs)}

          {:error, reason} ->
            diagnostic = ErrorDiagnostic.json_decode(reason)

            Logger.warning(
              "Commit-ref correction decoding failed (#{Map.get(diagnostic, "error", "invalid_json")})"
            )

            {:error, "commitRefCorrections.commitRefs"}
        end
      end
    )
  end

  defp correction_rows(db, assignment_ids) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT id, assignmentId, commitRefs, reason, evidenceArtifactId,
               actorKind, actorRef, cause, idempotencyKey, verifiedAt, createdAt
        FROM assignment_commit_ref_corrections
        WHERE assignmentId IN (SELECT value FROM json_each(?1))
        ORDER BY createdAt, id
        """,
        [JSON.encode!(assignment_ids)]
      )

    rows
  end

  defp correct(db, call) do
    params = Map.get(call, :params, %{})

    result =
      with {:ok, actor} <- actor(Map.get(call, :principal)),
           :ok <- valid_key(params[:idempotency_key]),
           :ok <- valid_reason(params[:reason]),
           :ok <- valid_artifact_id(params[:evidence_artifact_id]),
           {:ok, requested_refs} <- normalize_requested_refs(params[:commit_refs]),
           {:ok, prepared} <- prepare(db, call, actor, requested_refs) do
        case prepared do
          {:replay, %{verifiedAt: nil} = row} ->
            case verify_refs(db, row.commitRefs) do
              {:ok, _verified_refs} ->
                verified_at = System.system_time(:millisecond)
                maybe_after_verify(call, db)
                mark_existing_verified(db, call, actor, row, verified_at)

              {:error, failed_check} ->
                %{correction: row}
                |> warn_unverified_correction(failed_check)
            end

          {:replay, row} ->
            correction_result(row)

          {:new, context} ->
            case verify_refs(db, requested_refs) do
              {:ok, verified_refs} ->
                verified_at = System.system_time(:millisecond)
                maybe_after_verify(call, db)
                commit(db, call, actor, context, verified_refs, verified_at)

              {:error, failed_check} ->
                commit(db, call, actor, context, requested_refs, nil)
                |> warn_unverified_correction(failed_check)
            end
        end
      end

    case result do
      {:error, error} -> error
      result -> result
    end
  end

  defp correction_result(row), do: %{correction: row}

  defp mark_existing_verified(db, call, actor, original, verified_at) do
    transaction(db, fn txn ->
      with {:ok, context} <-
             authorize_context(txn, actor, original.assignmentId, original.evidenceArtifactId),
           :ok <- require_closed(context) do
        current = fetch!(txn, original.id)

        cond do
          Map.delete(current, :verifiedAt) != Map.delete(original, :verifiedAt) ->
            error(
              "correction_changed",
              "canonical commitRef correction changed during verification"
            )

          not is_nil(current.verifiedAt) ->
            %{correction: current}

          true ->
            Txn.q(
              txn,
              "UPDATE assignment_commit_ref_corrections SET verifiedAt = ?1 " <>
                "WHERE id = ?2 AND assignmentId = ?3 AND verifiedAt IS NULL",
              [verified_at, original.id, original.assignmentId]
            )

            case Txn.changes(txn) do
              1 ->
                WorkItemSummary.publish_assignment_change_in_txn(
                  txn,
                  original.assignmentId,
                  call
                )

                %{correction: fetch!(txn, original.id)}

              _ ->
                error(
                  "correction_changed",
                  "canonical commitRef correction changed during verification"
                )
            end
        end
      end
    end)
  end

  defp warn_unverified_correction(
         %{correction: %{verifiedAt: nil, assignmentId: assignment_id}} = result,
         failed_check
       ) do
    Logger.warning(
      "commit_ref_correction_unverified assignmentId=#{assignment_id} failedCheck=#{failed_check}"
    )

    Map.merge(result, %{
      warning: unverified_correction_warning(failed_check),
      verificationFailure: failed_check
    })
  end

  defp warn_unverified_correction(result, _failed_check), do: result

  defp unverified_correction_warning(failed_check),
    do: "commitRefs were recorded unverified; canonical Git check failed: #{failed_check}"

  defp ensure_nullable_verified_at(txn) do
    case upgrade_shape(txn) do
      :current -> :ok
      :required_verification -> rebuild_nullable_verified_at(txn)
    end
  end

  @doc false
  def upgrade_shape(%Txn{} = txn) do
    columns =
      Txn.q(txn, "PRAGMA table_info(assignment_commit_ref_corrections)")
      |> Enum.map(fn [_cid, name, type, not_null, _default, primary_key] ->
        {name, type, not_null, primary_key}
      end)

    legacy_columns =
      List.update_at(@column_shape, 10, fn {name, type, _not_null, primary_key} ->
        {name, type, 1, primary_key}
      end)

    cond do
      columns == [] -> :absent
      columns == @column_shape -> :current
      columns == legacy_columns -> :required_verification
      true -> raise ArgumentError, "assignment_commit_ref_corrections_incompatible_shape"
    end
  end

  defp rebuild_nullable_verified_at(txn) do
    :ok = Txn.exec(txn, @legacy_ddl)

    :ok =
      Txn.exec(txn, """
      INSERT INTO assignment_commit_ref_corrections_unverified_v1 (
        id, assignmentId, commitRefs, reason, evidenceArtifactId, actorKind,
        actorRef, cause, idempotencyKey, requestFingerprint, verifiedAt, createdAt
      )
      SELECT id, assignmentId, commitRefs, reason, evidenceArtifactId, actorKind,
             actorRef, cause, idempotencyKey, requestFingerprint, verifiedAt, createdAt
      FROM assignment_commit_ref_corrections
      """)

    :ok = Txn.exec(txn, "DROP INDEX IF EXISTS assignment_commit_ref_corrections_assignment")
    :ok = Txn.exec(txn, "DROP TABLE assignment_commit_ref_corrections")

    :ok =
      Txn.exec(
        txn,
        "ALTER TABLE assignment_commit_ref_corrections_unverified_v1 " <>
          "RENAME TO assignment_commit_ref_corrections"
      )

    :ok = Txn.exec(txn, @index_ddl)
    :ok
  end

  defp prepare(db, call, actor, refs) do
    transaction(db, fn txn ->
      with {:ok, assignment_id} <- resolve_visible_assignment(txn, call, actor),
           {:ok, artifact_id} <- resolve_artifact(txn, call.params[:evidence_artifact_id]),
           {:ok, context} <- authorize_context(txn, actor, assignment_id, artifact_id),
           :ok <- require_closed(context) do
        fingerprint =
          fingerprint(%{
            assignmentId: assignment_id,
            commitRefs: refs,
            evidenceArtifactId: artifact_id,
            reason: call.params[:reason]
          })

        case replay(txn, actor, call.params[:idempotency_key], fingerprint) do
          {:ok, row} ->
            {:ok, {:replay, row}}

          :conflict ->
            {:error,
             error(
               "idempotency_conflict",
               "idempotency key conflicts with a prior correction request"
             )}

          :new ->
            {:ok, {:new, Map.merge(context, %{fingerprint: fingerprint})}}
        end
      end
    end)
  end

  defp commit(db, call, actor, context, verified_refs, verified_at) do
    transaction(db, fn txn ->
      with {:ok, current} <-
             authorize_context(
               txn,
               actor,
               context.assignment_id,
               context.evidence_artifact_id
             ) do
        case replay(txn, actor, call.params[:idempotency_key], context.fingerprint) do
          {:ok, row} ->
            %{correction: row}

          :conflict ->
            error(
              "idempotency_conflict",
              "idempotency key conflicts with a prior correction request"
            )

          :new ->
            cond do
              current.state != "closed" ->
                error(
                  "assignment_open",
                  "canonical commitRef corrections require a closed assignment"
                )

              correction_exists?(txn, context.assignment_id) ->
                error(
                  "correction_exists",
                  "assignment already has a canonical commitRef correction"
                )

              true ->
                id = "crc_" <> Tightbeam.Id.uuid4()
                created_at = System.system_time(:millisecond)

                Txn.q(
                  txn,
                  """
                  INSERT INTO assignment_commit_ref_corrections
                    (id, assignmentId, commitRefs, reason, evidenceArtifactId,
                     actorKind, actorRef, cause, idempotencyKey, requestFingerprint,
                     verifiedAt, createdAt)
                  VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
                  """,
                  [
                    id,
                    context.assignment_id,
                    JSON.encode!(verified_refs),
                    call.params[:reason],
                    context.evidence_artifact_id,
                    actor.kind,
                    actor.ref,
                    @cause,
                    call.params[:idempotency_key],
                    context.fingerprint,
                    verified_at,
                    created_at
                  ]
                )

                WorkItemSummary.publish_assignment_change_in_txn(
                  txn,
                  context.assignment_id,
                  call
                )

                %{correction: fetch!(txn, id)}
            end
        end
      end
    end)
  end

  # Corrections are deliberately exact-id only. A session caller must be the
  # exact opener or in the target holder's product-owner lane.
  defp resolve_visible_assignment(txn, call, actor) do
    supplied = call.params[:assignment_id]

    authorize_assignment(txn, actor, supplied)
    |> case do
      {:ok, _context} -> {:ok, supplied}
      {:error, _error} = refused -> refused
    end
  end

  defp resolve_artifact(txn, supplied) do
    case Txn.q(txn, "SELECT artifactId FROM artifacts WHERE artifactId = ?1", [supplied]) do
      [[^supplied]] -> {:ok, supplied}
      [] -> {:error, error("invalid_evidence", "evidence artifact is unknown")}
    end
  end

  defp authorize_context(txn, actor, assignment_id, artifact_id) do
    with {:ok, context} <- authorize_assignment(txn, actor, assignment_id),
         :ok <- evidence_is_immutable(txn, artifact_id) do
      {:ok, Map.put(context, :evidence_artifact_id, artifact_id)}
    end
  end

  defp authorize_assignment(txn, actor, assignment_id) do
    case Txn.q(
           txn,
           """
           SELECT a.state, a.holderKey,
                  COALESCE(a.currentOpenerSessionKey,a.openedBySession), a.workItemId, w.ownerUserId
           FROM assignments AS a
           LEFT JOIN work_items AS w ON w.id = a.workItemId
           WHERE a.id = ?1
           """,
           [assignment_id]
         ) do
      [] ->
        {:error, error("unknown_assignment", "unknown assignment: #{assignment_id}")}

      [[state, holder, opened_by_session, work_item_id, owner_user_id]] ->
        context = %{
          assignment_id: assignment_id,
          state: state,
          holder: holder,
          opened_by_session: opened_by_session,
          work_item_id: work_item_id,
          owner_user_id: owner_user_id
        }

        if authorized?(txn, actor, context),
          do: {:ok, context},
          else: {:error, error("unknown_assignment", "unknown assignment: #{assignment_id}")}
    end
  end

  defp authorized?(_txn, _actor, %{work_item_id: nil}), do: false

  defp authorized?(_txn, %{kind: "user", ref: user}, %{owner_user_id: owner}),
    do: user == owner

  defp authorized?(txn, %{kind: "session", ref: caller}, %{owner_user_id: owner}) do
    Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [caller]) == [[owner]]
  end

  defp authorized?(_txn, %{kind: "process"}, _context), do: true

  # Historical backfill evidence can describe assignments across several work
  # items. The correction keeps the exact artifact id and its immutable hash as
  # provenance; it does not require synthetic copies on every target item.
  defp evidence_is_immutable(txn, artifact_id) do
    case Txn.q(
           txn,
           "SELECT contentSha256 FROM artifacts WHERE artifactId = ?1",
           [artifact_id]
         ) do
      [[sha]] when is_binary(sha) ->
        if Regex.match?(~r/\A[0-9a-f]{64}\z/, sha),
          do: :ok,
          else:
            {:error,
             error(
               "invalid_evidence",
               "evidence must be SHA-bound"
             )}

      _ ->
        {:error, error("invalid_evidence", "evidence must be SHA-bound")}
    end
  end

  defp require_closed(%{state: "closed"}), do: :ok

  defp require_closed(_context),
    do:
      {:error,
       error("assignment_open", "canonical commitRef corrections require a closed assignment")}

  defp replay(txn, actor, key, fingerprint) do
    case Txn.q(
           txn,
           """
           SELECT id, requestFingerprint
           FROM assignment_commit_ref_corrections
           WHERE actorKind = ?1 AND actorRef = ?2 AND idempotencyKey = ?3
           """,
           [actor.kind, actor.ref, key]
         ) do
      [] -> :new
      [[id, ^fingerprint]] -> {:ok, fetch!(txn, id)}
      [[_id, _other]] -> :conflict
    end
  end

  defp correction_exists?(txn, assignment_id) do
    Txn.q(txn, "SELECT 1 FROM assignment_commit_ref_corrections WHERE assignmentId = ?1", [
      assignment_id
    ]) == [[1]]
  end

  defp fetch!(txn, id) do
    [row] =
      Txn.q(
        txn,
        """
        SELECT id, assignmentId, commitRefs, reason, evidenceArtifactId,
               actorKind, actorRef, cause, idempotencyKey, verifiedAt, createdAt
        FROM assignment_commit_ref_corrections WHERE id = ?1
        """,
        [id]
      )

    correction(row)
  end

  defp correction([_, _, commit_refs | _] = row), do: correction(row, JSON.decode!(commit_refs))

  defp correction(
         [
           id,
           assignment_id,
           _commit_refs,
           reason,
           evidence_artifact_id,
           actor_kind,
           actor_ref,
           cause,
           idempotency_key,
           verified_at,
           created_at
         ],
         decoded_refs
       ) do
    %{
      id: id,
      assignmentId: assignment_id,
      commitRefs: decoded_refs,
      reason: reason,
      evidenceArtifactId: evidence_artifact_id,
      actorKind: actor_kind,
      actorRef: actor_ref,
      cause: cause,
      idempotencyKey: idempotency_key,
      verifiedAt: verified_at,
      createdAt: created_at
    }
  end

  defp normalize_requested_refs(refs) when is_list(refs) and refs != [] do
    refs
    |> Enum.reduce_while({:ok, []}, fn ref, {:ok, acc} ->
      case normalize_requested_ref(ref) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, normalized} ->
        sorted = Enum.sort_by(normalized, &{&1["repo"], &1["remote"], &1["ref"], &1["commit"]})

        if length(Enum.uniq(sorted)) == length(sorted),
          do: {:ok, sorted},
          else: {:error, error("invalid_commit_refs", "commitRefs must not contain duplicates")}

      error ->
        error
    end
  end

  defp normalize_requested_refs(_),
    do: {:error, error("invalid_commit_refs", "commitRefs must be a non-empty array")}

  defp normalize_requested_ref(ref) when is_map(ref) do
    normalized = Map.new(ref, fn {key, value} -> {to_string(key), value} end)

    with ["commit", "ref", "remote", "repo"] <- normalized |> Map.keys() |> Enum.sort(),
         commit when is_binary(commit) <- normalized["commit"],
         true <- Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, commit),
         ref_name when is_binary(ref_name) <- normalized["ref"],
         true <- Regex.match?(~r/\Arefs\/(?:heads|tags)\/[A-Za-z0-9._\/-]+\z/, ref_name),
         repo when is_binary(repo) <- normalized["repo"],
         [host, path] <- String.split(repo, ":", parts: 2),
         true <- host != "" and Path.type(path) == :absolute,
         remote when is_binary(remote) <- normalized["remote"],
         true <- String.trim(remote) != "" and byte_size(remote) <= 2000 do
      {:ok, normalized}
    else
      _ ->
        {:error,
         error(
           "invalid_commit_refs",
           "each commitRef requires exact repo, remote, ref, and commit fields"
         )}
    end
  end

  defp normalize_requested_ref(_),
    do: {:error, error("invalid_commit_refs", "each commitRef must be an object")}

  defp verify_refs(db, refs) do
    Enum.reduce_while(refs, {:ok, []}, fn ref, {:ok, acc} ->
      case verify_ref(db, ref) do
        {:ok, verified} -> {:cont, {:ok, [verified | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, verified} -> {:ok, Enum.reverse(verified)}
      error -> error
    end
  end

  defp verify_ref(db, ref) do
    [host, path] = String.split(ref["repo"], ":", parts: 2)

    with {:ok, configured_remote} <-
           checked_output(db, host, path, ["remote", "get-url", "origin"], "origin_url_lookup"),
         :ok <- declared_remote_check(ref["remote"], configured_remote),
         {:ok, commit} <-
           checked_output(
             db,
             host,
             path,
             ["rev-parse", "--verify", "#{ref["commit"]}^{commit}"],
             "declared_commit_resolution"
           ),
         :ok <- exact_commit_check(commit, ref["commit"]),
         {:ok, ref_commit} <-
           checked_output(
             db,
             host,
             path,
             ["rev-parse", "--verify", "#{ref["ref"]}^{commit}"],
             "declared_local_ref_resolution"
           ),
         {:ok, remote_ref_commit} <-
           checked_remote_ref_commit(db, host, path, configured_remote, ref["ref"]),
         :ok <- exact_ref_check(remote_ref_commit, ref_commit),
         :ok <- ancestor_check(db, host, path, commit, ref_commit) do
      {:ok, Map.put(ref, "verifiedRefCommit", ref_commit)}
    else
      {:error, failed_check} -> {:error, failed_check}
    end
  end

  defp checked_output(db, host, path, args, failed_check) do
    case git_output(db, host, path, args) do
      {:ok, output} -> {:ok, output}
      _ -> {:error, failed_check}
    end
  end

  defp declared_remote_check("origin", configured_remote) when configured_remote != "",
    do: :ok

  defp declared_remote_check(declared_remote, configured_remote)
       when declared_remote == configured_remote,
       do: :ok

  defp declared_remote_check(_declared_remote, _configured_remote),
    do: {:error, "declared_remote_matches_origin"}

  defp exact_commit_check(resolved, declared) when resolved == declared, do: :ok
  defp exact_commit_check(_resolved, _declared), do: {:error, "declared_commit_resolution"}

  defp exact_ref_check(remote, local) when remote == local, do: :ok
  defp exact_ref_check(_remote, _local), do: {:error, "remote_ref_matches_declared_local_ref"}

  defp ancestor_check(db, host, path, commit, ref_commit) do
    case git_status(db, host, path, ["merge-base", "--is-ancestor", commit, ref_commit]) do
      :ok -> :ok
      _ -> {:error, "commit_is_ancestor_of_declared_local_ref"}
    end
  end

  defp remote_ref_commit(db, host, path, remote, ref_name) do
    args = ["ls-remote", "--exit-code", remote, ref_name, "#{ref_name}^{}"]

    case run_git(db, host, path, args) do
      {output, 0} ->
        parse_remote_ref_output(output, ref_name)

      {_output, status} when is_integer(status) ->
        Logger.warning("Commit-ref remote ref resolution failed (exit_status=#{status})")
        :error

      {:error, reason} ->
        Logger.warning("Commit-ref remote ref resolution failed (#{exit_class(reason)})")
        :error

      _other ->
        Logger.warning("Commit-ref remote ref resolution failed (unclassified)")
        :error
    end
  end

  defp parse_remote_ref_output(output, ref_name) do
    case String.split(String.trim(output), "\n", trim: true) do
      [] ->
        Logger.warning("Commit-ref remote ref resolution returned empty output")
        :error

      lines ->
        parsed = Map.new(lines, &parse_remote_ref_line/1)

        case parsed["#{ref_name}^{}"] || parsed[ref_name] do
          commit when is_binary(commit) ->
            if Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, commit) do
              {:ok, commit}
            else
              Logger.warning("Commit-ref remote ref resolution returned malformed commit OID")
              :error
            end

          _ ->
            Logger.warning("Commit-ref remote ref resolution found no matching ref")
            :error
        end
    end
  end

  defp checked_remote_ref_commit(db, host, path, remote, ref_name) do
    case remote_ref_commit(db, host, path, remote, ref_name) do
      {:ok, commit} -> {:ok, commit}
      _ -> {:error, "declared_remote_ref_resolution"}
    end
  end

  defp parse_remote_ref_line(line) do
    case String.split(line, "\t", parts: 2) do
      [commit, ref_name] -> {ref_name, commit}
      _ -> {"", ""}
    end
  end

  defp maybe_after_verify(call, db) do
    case Map.get(call, :on_refs_verified) do
      fun when is_function(fun, 1) -> fun.(db)
      _ -> :ok
    end
  end

  defp git_output(db, host, path, args) do
    case run_git(db, host, path, args) do
      {output, 0} -> {:ok, String.trim(output)}
      _ -> :error
    end
  end

  defp git_status(db, host, path, args) do
    case run_git(db, host, path, args) do
      {_output, 0} -> :ok
      _ -> :error
    end
  end

  defp run_git(db, host, path, args) do
    base_dir =
      Tightbeam.BaseDir.configured()

    case Placement.hosts(base_dir, db)[host] do
      %{ssh: nil} ->
        command("git", ["-C", path | args])

      %{ssh: destination} when is_binary(destination) ->
        remote_command = ["git", "-C", path | args] |> Enum.map_join(" ", &shell_quote/1)

        command(
          "ssh",
          Support.ssh_opts() ++ [destination, "sh", "-c", shell_quote(remote_command)]
        )

      nil ->
        {:error, :unknown_host}
    end
  rescue
    error ->
      Logger.warning(
        "Commit-ref git verification failed with exception (#{inspect(error.__struct__)})"
      )

      {:error, :verification_failed}
  catch
    :exit, reason ->
      Logger.warning("Commit-ref git verification exited (#{exit_class(reason)})")
      {:error, :verification_failed}
  end

  defp exit_class({reason, {GenServer, :call, _}}), do: exit_class(reason)
  defp exit_class(reason) when is_atom(reason), do: reason
  defp exit_class({tag, _detail}) when is_atom(tag), do: tag
  defp exit_class(_reason), do: :unclassified

  defp command(executable, args) do
    runner = Application.get_env(:tightbeam, :commit_ref_command, &System.cmd/3)
    runner.(executable, args, stderr_to_stdout: true)
  end

  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  defp actor({:user, ref}) when is_binary(ref), do: {:ok, %{kind: "user", ref: ref}}
  defp actor({:session, ref}) when is_binary(ref), do: {:ok, %{kind: "session", ref: ref}}

  defp actor({:process, ref}), do: {:ok, %{kind: "process", ref: ref}}

  defp actor(_),
    do:
      {:error,
       error(
         "principal_required",
         "commitRef correction requires an authenticated principal"
       )}

  defp valid_key(key) when is_binary(key) do
    if String.trim(key) != "" and String.length(key) <= 200,
      do: :ok,
      else:
        {:error,
         error("invalid_idempotency_key", "idempotencyKey must be 1..200 non-blank characters")}
  end

  defp valid_key(_), do: {:error, error("invalid_idempotency_key", "idempotencyKey is required")}

  defp valid_reason(reason) when is_binary(reason) do
    if String.trim(reason) != "" and length(String.to_charlist(reason)) <= 4000,
      do: :ok,
      else: {:error, error("invalid_reason", "reason must be 1..4000 non-blank characters")}
  end

  defp valid_reason(_), do: {:error, error("invalid_reason", "reason is required")}

  defp valid_artifact_id(id) when is_binary(id) and id != "", do: :ok

  defp valid_artifact_id(_),
    do: {:error, error("invalid_evidence", "evidenceArtifactId is required")}

  defp fingerprint(value) do
    :crypto.hash(:sha256, :erlang.term_to_binary(value, minor_version: 2))
    |> Base.encode16(case: :lower)
  end

  defp transaction(db, fun) do
    case DB.transaction(db, fun) do
      {:ok, {:ok, value}} -> {:ok, value}
      {:ok, {:error, error}} -> {:error, error}
      {:ok, value} -> value
      {:error, error} -> raise error
    end
  end

  defp error(code, message), do: %{code: code, message: message}
end
