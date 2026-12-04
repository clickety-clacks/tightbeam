defmodule Tightbeam.RailRemedy do
  @moduledoc "Active rail remedy execution and durable remedy-episode lifecycle."

  alias Tightbeam.{
    DB,
    DeliveryResponsibilities,
    Dispatch,
    ErrorDiagnostic,
    EventLog,
    Idempotency,
    Org,
    RecurrenceSuppression,
    Roles,
    Rules,
    Wakes
  }

  require Logger

  alias Tightbeam.DB.Txn

  @ttl_ms 60_000
  @token_re ~r/\{([^{}]+)\}/

  @ddl """
  CREATE TABLE IF NOT EXISTS rail_remedy_episodes (
    statute     TEXT    NOT NULL,
    subject     TEXT    NOT NULL,
    status      TEXT    NOT NULL CHECK (status IN ('claimed','dispatched','live','closed')),
    producerKey TEXT,
    noticeState TEXT NULL,
    occurrence  INTEGER NOT NULL,
    rewakeCount INTEGER NOT NULL,
    claimToken  TEXT    NOT NULL,
    openedAt    INTEGER NOT NULL,
    closedAt    INTEGER,
    PRIMARY KEY (statute, subject)
  );
  """

  @type outcome :: %{
          optional(:denial) => map(),
          optional(:diagnostic) => map(),
          outcome: String.t(),
          producer_id: String.t() | nil
        }

  @spec ensure_schema(DB.server()) :: :ok
  def ensure_schema(db \\ Tightbeam.DB), do: DB.execute(db, @ddl)

  @doc false
  def resolve_notice(db, notice, bindings) when is_map(notice) and is_map(bindings) do
    target = Map.take(notice, [:target_role, :target_session])
    params = Map.take(notice, [:prompt])
    idempotency = Map.take(notice, [:idempotency_key])

    with {:ok, resolved_target} <- resolve_map(target, bindings),
         {:ok, resolved_params} <- resolve_map(params, bindings),
         {:ok, resolved_idempotency} <- resolve_map(idempotency, bindings),
         {:ok, resolved} <-
           bind_target(db, "wake", %{target: resolved_target, params: resolved_params}) do
      resolved =
        resolved
        |> Map.merge(Map.take(bindings, [:assignment_id, :work_item_id]))
        |> Map.put(:idempotency_key, resolved_idempotency[:idempotency_key])

      {:ok, resolved}
    end
  end

  @doc "Fire one remedy decision through the episode CAS and producer dispatch."
  @spec fire(DB.server(), Dispatch.handlers(), map(), String.t(), map()) :: outcome()
  def fire(
        db,
        _handlers,
        %{remedy: %{action: "wake", accountable_notice: true}} = rule,
        subject,
        call
      ) do
    result =
      with {:ok, context} <- binding_context(db, subject, call),
           {:ok, resolved} <- resolve_remedy(rule.remedy, context),
           {:ok, resolved} <- bind_target(db, "wake", resolved),
           {:ok, wake} <- store_completion_notice(db, rule, call, context, resolved) do
        %{outcome: "notice-stored", producer_id: wake.wake_id}
      else
        {:error, {:assignment_not_open, _assignment_id}} ->
          %{outcome: "assignment-not-open", producer_id: nil}

        {:error, reason} ->
          %{
            outcome: "notice-unavailable",
            producer_id: nil,
            diagnostic: ErrorDiagnostic.from_reason(reason)
          }
      end

    lifecycle(db, rule, subject, call, result)
    result
  end

  def fire(db, handlers, rule, subject, call) do
    fire_legacy(db, handlers, rule, subject, call)
  end

  defp fire_legacy(db, handlers, rule, subject, call) do
    result =
      with {:ok, context} <- binding_context(db, subject, call),
           :ok <- filing_binding(call, context, subject),
           {:ok, resolved} <- resolve_remedy(rule.remedy, context),
           {:ok, resolved} <- bind_target(db, rule.remedy.action, resolved) do
        route_episode(db, handlers, rule, subject, call, context, resolved)
      else
        {:error, {:assignment_not_open, _assignment_id}} ->
          %{outcome: "assignment-not-open", producer_id: nil}

        {:error, unbound} ->
          %{
            outcome: "unbound",
            producer_id: nil,
            diagnostic: ErrorDiagnostic.from_reason(unbound)
          }
      end

    lifecycle(db, rule, subject, call, result)
    result
  end

  defp filing_binding(%{edge: :row_commit, params: params} = call, context, subject) do
    cond do
      params[:decision_request_id] != subject -> {:error, :unbound_decision_request}
      not is_binary(params[:assignment_id]) -> {:error, :unbound_assignment}
      context.owner != call.predicate_owner_user_id -> {:error, :foreign_owner_assignment}
      true -> :ok
    end
  end

  defp filing_binding(_call, _context, _subject), do: :ok

  @doc "Return the occurrence when one statute/subject episode is live."
  @spec live?(DB.server(), String.t(), String.t()) :: pos_integer() | nil
  def live?(db, statute, subject) do
    case DB.query(
           db,
           "SELECT occurrence FROM rail_remedy_episodes WHERE statute = ?1 AND subject = ?2 AND status = 'live'",
           [statute, subject]
         ) do
      {:ok, [[occurrence]]} -> occurrence
      _ -> nil
    end
  end

  @doc "Actor-owned live-to-closed CAS for one passed statute occurrence."
  @spec close(DB.server(), String.t(), String.t(), pos_integer()) :: boolean()
  def close(db, statute, subject, occurrence) do
    case DB.transaction(db, fn txn ->
           Txn.q(
             txn,
             """
             UPDATE rail_remedy_episodes SET status = 'closed', closedAt = ?4
             WHERE statute = ?1 AND subject = ?2 AND occurrence = ?3 AND status = 'live'
             """,
             [statute, subject, occurrence, now()]
           )

           won? = Txn.changes(txn) == 1

           won?
         end) do
      {:ok, won?} -> won?
      {:error, error} -> raise error
    end
  end

  @doc false
  @spec dispose_assignment_in_txn(Txn.t(), String.t(), map()) :: %{
          canceled_wakes: non_neg_integer(),
          closed_episodes: non_neg_integer()
        }
  def dispose_assignment_in_txn(%Txn{} = txn, assignment_id, cancellation)
      when is_binary(assignment_id) and is_map(cancellation) do
    specific_wake_id = Map.get(cancellation, :wake_id)

    wake_ids =
      Txn.q(
        txn,
        """
        SELECT wakeId
        FROM wakes
        WHERE state = 'pending' AND origin LIKE 'remedy:%'
          AND (assignmentId = ?1 OR (?2 IS NOT NULL AND wakeId = ?2))
        ORDER BY wakeId
        """,
        [assignment_id, specific_wake_id]
      )

    canceled_wakes =
      Enum.reduce(wake_ids, 0, fn [wake_id], count ->
        case Wakes.cancel_in_txn(txn, Map.put(cancellation, :wake_id, wake_id)) do
          true -> count + 1
          other -> raise "remedy wake disposal failed for #{wake_id}: #{inspect(other)}"
        end
      end)

    Txn.q(
      txn,
      """
      UPDATE rail_remedy_episodes
      SET status = 'closed', closedAt = ?2
      WHERE subject = ?1 AND status != 'closed'
      """,
      [assignment_id, now()]
    )

    closed_episodes = Txn.changes(txn)

    if canceled_wakes > 0 or closed_episodes > 0 do
      EventLog.lifecycle_in_txn(
        txn,
        "rail_remedy_disposed",
        assignment_id,
        JSON.encode!(%{canceled_wakes: canceled_wakes, closed_episodes: closed_episodes})
      )
    end

    %{canceled_wakes: canceled_wakes, closed_episodes: closed_episodes}
  end

  @doc false
  def episode(db, statute, subject) do
    read_episode(db, statute, subject)
  end

  defp route_episode(db, handlers, rule, subject, call, context, resolved) do
    row = read_episode(db, rule.name, subject)

    case claim(db, rule, subject, context, row) do
      {:claimed, token, occurrence, reopened?} ->
        lease_and_dispatch(
          db,
          handlers,
          rule,
          subject,
          call,
          context,
          resolved,
          token,
          occurrence,
          reopened?
        )

      :occupied ->
        occupied_episode(db, handlers, rule, subject, call, context, resolved)
    end
  end

  defp claim(db, rule, subject, _context, nil) do
    token = claim_token()

    if cas(
         db,
         """
         INSERT INTO rail_remedy_episodes
           (statute, subject, status, occurrence, rewakeCount, claimToken, openedAt)
         VALUES (?1, ?2, 'claimed', 1, 0, ?3, ?4)
         ON CONFLICT DO NOTHING
         """,
         [rule.name, subject, token, now()]
       ) do
      {:claimed, token, 1, false}
    else
      :occupied
    end
  end

  defp claim(db, rule, subject, _context, %{status: "closed", occurrence: occurrence}) do
    token = claim_token()

    if cas(
         db,
         """
         UPDATE rail_remedy_episodes
         SET status = 'claimed', producerKey = NULL, occurrence = occurrence + 1,
             rewakeCount = 0, claimToken = ?4, openedAt = ?5, closedAt = NULL
         WHERE statute = ?1 AND subject = ?2 AND status = 'closed' AND occurrence = ?3
         """,
         [rule.name, subject, occurrence, token, now()]
       ) do
      {:claimed, token, occurrence + 1, true}
    else
      :occupied
    end
  end

  defp claim(
         db,
         rule,
         subject,
         _context,
         %{status: status, occurrence: occurrence, opened_at: opened_at}
       )
       when status in ["claimed", "dispatched"] do
    token = claim_token()
    current = now()

    if opened_at < current - @ttl_ms and
         cas(
           db,
           """
           UPDATE rail_remedy_episodes
           SET status = 'claimed', producerKey = NULL, claimToken = ?5, openedAt = ?6
           WHERE statute = ?1 AND subject = ?2
             AND status IN ('claimed','dispatched') AND openedAt < ?3
             AND occurrence = ?4
           """,
           [rule.name, subject, current - @ttl_ms, occurrence, token, current]
         ) do
      {:claimed, token, occurrence, false}
    else
      :occupied
    end
  end

  defp claim(
         db,
         rule,
         subject,
         context,
         %{status: "live", occurrence: occurrence, producer_key: producer_key}
       ) do
    if producer_dead?(db, rule, context, subject, occurrence, producer_key) do
      token = claim_token()

      if cas(
           db,
           """
           UPDATE rail_remedy_episodes
           SET status = 'claimed', producerKey = NULL, occurrence = occurrence + 1,
               rewakeCount = 0, claimToken = ?4, openedAt = ?5, closedAt = NULL
           WHERE statute = ?1 AND subject = ?2 AND status = 'live' AND occurrence = ?3
           """,
           [rule.name, subject, occurrence, token, now()]
         ) do
        {:claimed, token, occurrence + 1, true}
      else
        :occupied
      end
    else
      :occupied
    end
  end

  defp lease_and_dispatch(
         db,
         handlers,
         rule,
         subject,
         call,
         context,
         resolved,
         token,
         occurrence,
         reopened?
       ) do
    won? =
      cas(
        db,
        """
        UPDATE rail_remedy_episodes
        SET status = 'dispatched'
        WHERE statute = ?1 AND subject = ?2 AND status = 'claimed' AND claimToken = ?3
        """,
        [rule.name, subject, token]
      )

    if won? do
      key = dispatch_key(rule.name, subject, occurrence)

      with {:ok, producer_call, producer_hint} <-
             producer_call(db, rule, context, resolved, key),
           :ok <- prepare_first_recurrence(db, rule, subject, call, key),
           {:ok, result} <- Dispatch.dispatch(db, handlers, producer_call),
           producer_id when is_binary(producer_id) <-
             producer_id(rule.remedy.action, result, producer_hint),
           :ok <-
             record_first_recurrence(db, rule, subject, call, resolved, producer_id, key) do
        if cas(
             db,
             """
             UPDATE rail_remedy_episodes
             SET status = 'live', producerKey = ?4
             WHERE statute = ?1 AND subject = ?2
               AND status = 'dispatched' AND claimToken = ?3
             """,
             [rule.name, subject, token, producer_id]
           ) do
          %{
            outcome: if(reopened?, do: "reopened-dispatched", else: "claimed-dispatched"),
            producer_id: producer_id
          }
        else
          %{outcome: "claimed-dispatched", producer_id: nil}
        end
      else
        {:decision_pending, decision_id} ->
          release_dispatch(db, rule.name, subject, token)
          %{outcome: "blocked", producer_id: nil, pending_decision_id: decision_id}

        {:error, %{code: "rule_denied"} = denial}
        when rule.remedy.on_rule_denied == "surface" ->
          release_dispatch(db, rule.name, subject, token)
          %{outcome: "blocked", producer_id: nil, denial: denial}

        reason ->
          release_dispatch(db, rule.name, subject, token)
          result = %{outcome: "blocked", producer_id: nil}

          if Map.get(call, :edge) == :row_commit,
            do: Map.put(result, :diagnostic, ErrorDiagnostic.from_reason(reason)),
            else: result
      end
    else
      %{outcome: "claimed-dispatched", producer_id: nil}
    end
  end

  defp occupied_episode(db, handlers, rule, subject, call, context, resolved) do
    case read_episode(db, rule.name, subject) do
      %{status: "live", claim_token: token, occurrence: occurrence} = row ->
        if producer_live?(db, rule.remedy.action, row.producer_key) do
          target =
            rewake_target(db, rule.remedy.action, subject, context, resolved, row.producer_key)

          case repeat_recurrence(db, rule, subject, call, target) do
            :suppressed ->
              %{outcome: "recurrence-suppressed", producer_id: row.producer_key}

            :deliver ->
              %{outcome: "recurrence-suppressed", producer_id: row.producer_key}

            {:rearmed, _generation} ->
              if close(db, rule.name, subject, occurrence) do
                route_episode(db, handlers, rule, subject, call, context, resolved)
              else
                %{outcome: "recurrence-suppressed", producer_id: row.producer_key}
              end

            _ ->
              rewake(
                db,
                handlers,
                rule,
                subject,
                call,
                context,
                resolved,
                token,
                occurrence,
                row.producer_key
              )
          end
        else
          %{outcome: "blocked", producer_id: row.producer_key}
        end

      %{producer_key: producer_key} ->
        %{outcome: "claimed-dispatched", producer_id: producer_key}

      nil ->
        %{outcome: "claimed-dispatched", producer_id: nil}
    end
  end

  defp rewake(
         db,
         handlers,
         rule,
         subject,
         _call,
         context,
         resolved,
         token,
         occurrence,
         producer_key
       ) do
    case increment_rewake(db, rule.name, subject, token) do
      {:ok, rewake_count} ->
        target =
          rewake_target(db, rule.remedy.action, subject, context, resolved, producer_key)

        key = rewake_key(rule.name, subject, occurrence, rewake_count)

        if is_binary(target) do
          principal = remedy_principal(rule.name, "wake", context.owner)

          wake_call =
            %{
              verb: "wake",
              origin: "remedy:#{rule.name}",
              principal: principal,
              session_key: target,
              params: %{
                prompt:
                  Tightbeam.Reminders.render_db(db, "remedy-pending", %{
                    rule: rule.name,
                    subject: subject
                  }),
                after_ms: 0,
                nudge: false,
                idempotency_key: key
              }
            }
            |> maybe_put(:bound_assignment_id, context.remedy_assignment_id)

          _ = Dispatch.dispatch(db, handlers, wake_call)
        end

        %{outcome: "rewake", producer_id: producer_key}

      :lost ->
        %{outcome: "claimed-dispatched", producer_id: nil}
    end
  end

  defp increment_rewake(db, statute, subject, token) do
    case DB.transaction(db, fn txn ->
           Txn.q(
             txn,
             """
             UPDATE rail_remedy_episodes
             SET rewakeCount = rewakeCount + 1
             WHERE statute = ?1 AND subject = ?2 AND status = 'live' AND claimToken = ?3
             """,
             [statute, subject, token]
           )

           if Txn.changes(txn) == 1 do
             [[count]] =
               Txn.q(
                 txn,
                 "SELECT rewakeCount FROM rail_remedy_episodes WHERE statute = ?1 AND subject = ?2",
                 [statute, subject]
               )

             {:ok, count}
           else
             :lost
           end
         end) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  defp producer_call(_db, rule, context, resolved, key) do
    action = rule.remedy.action
    principal = remedy_principal(rule.name, action, context.owner)
    origin = "remedy:#{rule.name}"

    case action do
      "assign" ->
        {:ok,
         build_assign_call(
           origin,
           principal,
           resolved.bound_session,
           resolved.target.target_role,
           resolved.params,
           key
         ), nil}

      "wake" ->
        params =
          resolved.params
          |> rename_param(:after, :after_ms)
          |> Map.put(:idempotency_key, key)

        call =
          %{
            verb: "wake",
            origin: origin,
            principal: principal,
            session_key: resolved.bound_session,
            target_role: resolved.target[:target_role],
            params: params
          }
          |> maybe_put(:bound_assignment_id, context.remedy_assignment_id)

        {:ok, call, resolved.bound_session}

      "spawn" ->
        target = resolved.target

        params =
          %{
            display_name: resolved.params[:display] || target.name,
            handle: target.name,
            harness: target.harness,
            model: target.model,
            idempotency_key: key
          }
          |> maybe_put(:effort, target[:effort])
          |> maybe_put(:context, target[:context])
          |> maybe_put(:archetype, target[:archetype])
          |> maybe_put(:host, target[:host])

        {:ok,
         %{
           verb: "spawn",
           origin: origin,
           principal: principal,
           session_key: nil,
           params: params
         }, nil}
    end
  end

  @doc false
  # Row-reaction assignment actions use the same scoped remedy voice and
  # command shape as an ordinary assign remedy. The command still performs its
  # normal authorization and work-item/holder checks when it is dispatched.
  def assign_action_call(db, statute, owner, target_role, params, key)
      when is_binary(statute) and is_binary(owner) and is_binary(target_role) and
             is_map(params) and is_binary(key) do
    case Roles.resolve(db, target_role) do
      {:ok, session, false} ->
        {:ok,
         build_assign_call(
           "remedy:#{statute}",
           remedy_principal(statute, "assign", owner),
           session,
           target_role,
           params,
           key
         )}

      _ ->
        {:error, :unbound_role}
    end
  end

  defp build_assign_call(origin, principal, session, role, params, key) do
    params =
      params
      |> rename_param(:reviews, :reviews_assignment_id)
      |> rename_param(:work_item, :work_item_id)
      |> Map.put(:idempotency_key, key)

    %{
      verb: "assign",
      origin: origin,
      principal: principal,
      session_key: session,
      target_role: role,
      role_fallback: false,
      params: params
    }
  end

  defp bind_target(db, "assign", %{target: %{target_role: role}} = resolved) do
    case Roles.resolve(db, role) do
      {:ok, key, false} -> {:ok, Map.put(resolved, :bound_session, key)}
      _ -> {:error, :unbound_role}
    end
  end

  defp bind_target(db, "wake", %{target: %{target_role: role}} = resolved) do
    case Roles.resolve(db, role) do
      {:ok, key, false} -> {:ok, Map.put(resolved, :bound_session, key)}
      _ -> {:error, :unbound_role}
    end
  end

  defp bind_target(_db, "wake", %{target: %{target_session: key}} = resolved)
       when is_binary(key),
       do: {:ok, Map.put(resolved, :bound_session, key)}

  defp bind_target(_db, "spawn", resolved), do: {:ok, resolved}

  # The holder cannot staff its own review, so the notice goes to whoever is
  # accountable for the assignment now rather than to the rule's bound holder.
  defp store_completion_notice(db, rule, call, context, resolved) do
    case DB.transaction(db, fn txn ->
           case review_notice_recipient_in_txn(txn, context.assignment_id) do
             {:ok, recipient} ->
               wake =
                 Wakes.schedule_in_txn(txn, %{
                   session_key: recipient.session_key,
                   origin: "remedy:#{rule.name}",
                   prompt: resolved.params.prompt,
                   due_at: now(),
                   owner_user_id: recipient.owner_user_id,
                   work_item_id: recipient.work_item_id || context.work_item_id,
                   assignment_id: context.assignment_id,
                   # The rule generated this notice; attributing it to the current actor
                   # would make the wake itself restart that assignment's inactivity clock.
                   summon: true
                 })

               EventLog.lifecycle_in_txn(
                 txn,
                 "rule_notice",
                 wake.wake_id,
                 JSON.encode!(%{rule: rule.name, principal: call.origin})
               )

               {:ok, wake}

             {:error, reason} ->
               {:error, reason}
           end
         end) do
      {:ok, {:ok, wake}} -> {:ok, wake}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # Delegated opener first, then the work item's current accountable recipient,
  # the opener, and the owner's main session; the first active session owned by
  # the assignment's owner receives the notice.
  @doc false
  def review_notice_recipient_in_txn(txn, assignment_id) do
    case Txn.q(
           txn,
           """
           SELECT a.openedByUser,COALESCE(a.currentOpenerSessionKey,a.openedBySession),a.workItemId,
             COALESCE(w.ownerUserId,a.openedByUser,opener.ownerUserId)
           FROM assignments a
           LEFT JOIN work_items w ON w.id=a.workItemId
           LEFT JOIN sessions opener ON opener.sessionKey=COALESCE(a.currentOpenerSessionKey,a.openedBySession)
           WHERE a.id=?1
           """,
           [assignment_id]
         ) do
      [[opened_by_user, opened_by_session, work_item_id, owner]] ->
        owned_active? = fn key ->
          Txn.q(
            txn,
            "SELECT 1 FROM sessions WHERE sessionKey=?1 AND ownerUserId=?2 AND state='active'",
            [key, owner]
          ) == [[1]]
        end

        current =
          if is_binary(work_item_id) do
            DeliveryResponsibilities.current_accountable_recipient_in_txn(
              txn,
              work_item_id,
              owner
            )
          end

        opener =
          cond do
            is_binary(opened_by_user) and opened_by_user == owner ->
              Org.personal_session_key(owner)

            is_binary(opened_by_session) and owned_active?.(opened_by_session) ->
              opened_by_session

            true ->
              nil
          end

        delegated_opener =
          if is_binary(opener) and is_binary(opened_by_session) and is_binary(work_item_id) and
               DeliveryResponsibilities.responsibility_in_txn(
                 txn,
                 opened_by_session,
                 work_item_id
               ) == "delegated",
             do: opener

        owner_main = if is_binary(owner), do: Org.personal_session_key(owner)

        [delegated_opener, current, opener, owner_main]
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.find(owned_active?)
        |> case do
          recipient when is_binary(recipient) ->
            {:ok, %{session_key: recipient, owner_user_id: owner, work_item_id: work_item_id}}

          nil ->
            {:error,
             %{
               reason: :missing_accountable_owner,
               owner_user_id: owner,
               work_item_id: work_item_id
             }}
        end

      _ ->
        {:error, %{reason: :missing_assignment}}
    end
  end

  defp producer_id("assign", %{id: id}, _hint), do: id
  defp producer_id("spawn", %{session_key: key}, _hint), do: key
  defp producer_id("wake", %{wake_id: id}, _hint) when is_binary(id), do: id
  defp producer_id("wake", %{"wakeId" => id}, _hint) when is_binary(id), do: id
  defp producer_id("wake", %{suppressed: true}, _hint), do: nil
  defp producer_id("wake", _result, hint), do: hint
  defp producer_id(_action, _result, _hint), do: nil

  defp rewake_target(db, "assign", subject, context, _resolved, producer_key) do
    if latest_episode_review_holder_verdict(db, subject, producer_key) do
      context.holder_key
    else
      case DB.query(db, "SELECT holderKey FROM assignments WHERE id = ?1", [producer_key]) do
        {:ok, [[holder_key]]} -> holder_key
        _ -> nil
      end
    end
  end

  defp rewake_target(
         _db,
         _action,
         _subject,
         _context,
         %{target: %{target_session: key}},
         _producer_key
       ),
       do: key

  defp rewake_target(_db, _action, _subject, _context, _resolved, producer_key),
    do: producer_key

  defp latest_episode_review_holder_verdict(db, subject, producer_key) do
    case DB.query(
           db,
           """
           SELECT v.verdictKind
           FROM assignments r
           JOIN attests v ON v.assignmentId = r.id
           WHERE r.id = ?2
             AND r.reviewsAssignmentId = ?1
             AND v.kind = 'verdict'
             AND v.bySession = r.holderKey
             AND (
               SELECT COUNT(*)
               FROM assignments linked
               WHERE linked.reviewsAssignmentId = ?1
             ) = 1
           ORDER BY v.ts DESC, v.rowid DESC LIMIT 1
           """,
           [subject, producer_key]
         ) do
      {:ok, [[kind]]} -> kind
      _ -> nil
    end
  end

  defp producer_dead?(db, rule, context, subject, occurrence, producer_key) do
    not producer_live?(db, rule.remedy.action, producer_key) and
      idempotency_points_to?(
        db,
        rule,
        context,
        dispatch_key(rule.name, subject, occurrence),
        producer_key
      )
  end

  defp producer_live?(_db, _action, nil), do: false

  defp producer_live?(db, "assign", producer_key) do
    match?(
      {:ok, [["open"]]},
      DB.query(db, "SELECT state FROM assignments WHERE id = ?1", [producer_key])
    )
  end

  defp producer_live?(db, "wake", producer_key) do
    match?(
      {:ok, [[1]]},
      DB.query(
        db,
        """
        SELECT 1
        FROM wakes w
        JOIN sessions s ON s.sessionKey = w.sessionKey
        WHERE w.wakeId = ?1 AND s.state = 'active'
        """,
        [producer_key]
      )
    )
  end

  defp producer_live?(db, _action, producer_key) do
    match?(%{state: "active"}, Org.get(db, producer_key))
  end

  defp idempotency_points_to?(db, rule, context, key, producer_key) do
    owner =
      case rule.remedy.action do
        "assign" -> "user:" <> context.owner
        "spawn" -> context.owner
        "wake" -> "remedy:" <> rule.name
      end

    case Idempotency.get(db, owner, rule.remedy.action, key) do
      %{session_key: ^producer_key} when rule.remedy.action == "wake" ->
        not is_nil(Wakes.get(db, producer_key))

      %{session_key: ^producer_key} ->
        true

      _ ->
        false
    end
  end

  defp release_dispatch(db, statute, subject, token) do
    cas(
      db,
      """
      DELETE FROM rail_remedy_episodes
      WHERE statute = ?1 AND subject = ?2 AND status = 'dispatched' AND claimToken = ?3
      """,
      [statute, subject, token]
    )
  end

  defp binding_context(db, subject, call) do
    assignment_id = binding_assignment_id(db, subject, call)

    case DB.query(
           db,
           """
           SELECT a.id, a.workItemId, a.holderKey, a.holderRole, s.archetype, s.ownerUserId,
                  a.state
           FROM assignments a
           JOIN sessions s ON s.sessionKey = a.holderKey
           WHERE a.id = ?1
           """,
           [assignment_id]
         ) do
      {:ok, [[assignment_id, work_item_id, holder_key, holder_role, archetype, owner, state]]}
      when state == "open" or assignment_id != subject ->
        {:ok,
         %{
           assignment_id: assignment_id,
           remedy_assignment_id: if(assignment_id == subject, do: assignment_id),
           work_item_id: work_item_id,
           holder_key: holder_key,
           holder_role: holder_role,
           holder_archetype: archetype,
           caller_origin: call.origin,
           decision_request_id: Map.get(call.params, :decision_request_id),
           owner: owner
         }}

      {:ok, [[assignment_id, _work_item, _holder, _role, _archetype, _owner, _state]]} ->
        {:error, {:assignment_not_open, assignment_id}}

      _ ->
        {:error, :unbound_assignment}
    end
  end

  defp binding_assignment_id(db, subject, call) do
    case Map.get(call.params, :assignment_id) do
      assignment_id when is_binary(assignment_id) ->
        assignment_id

      _ ->
        case {call.verb, Map.get(call.params, :work_item_id)} do
          {"dispatch", work_item_id} when is_binary(work_item_id) ->
            case DB.query(
                   db,
                   """
                   SELECT id
                   FROM assignments
                   WHERE workItemId = ?1
                     AND reviewsAssignmentId IS NULL
                     AND state = 'closed'
                     AND outcome = 'completed'
                   ORDER BY closedAt DESC, id DESC
                   LIMIT 1
                   """,
                   [work_item_id]
                 ) do
              {:ok, [[assignment_id]]} -> assignment_id
              _ -> subject
            end

          _ ->
            subject
        end
    end
  end

  defp resolve_remedy(remedy, context) do
    bindings =
      Map.take(
        context,
        ~w(assignment_id work_item_id holder_key holder_role holder_archetype caller_origin decision_request_id)a
      )

    with {:ok, target} <- resolve_map(remedy.target, bindings),
         {:ok, params} <- resolve_map(remedy.params, bindings) do
      {:ok, %{target: target, params: params}}
    end
  end

  defp resolve_map(map, bindings) do
    Enum.reduce_while(map, {:ok, %{}}, fn
      {key, values}, {:ok, acc} when key == :files and is_list(values) ->
        case resolve_list(values, bindings) do
          {:ok, resolved} -> {:cont, {:ok, Map.put(acc, key, resolved)}}
          error -> {:halt, error}
        end

      {key, value}, {:ok, acc} ->
        embedded? = key in [:subject, :prompt, :display, :idempotency_key]

        case resolve_value(value, bindings, embedded?) do
          {:ok, resolved} -> {:cont, {:ok, Map.put(acc, key, resolved)}}
          error -> {:halt, error}
        end
    end)
  end

  defp resolve_list(values, bindings) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case resolve_value(value, bindings, false) do
        {:ok, resolved} -> {:cont, {:ok, [resolved | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp resolve_value(value, _bindings, _embedded?) when not is_binary(value), do: {:ok, value}

  defp resolve_value(value, bindings, false) do
    case Regex.run(~r/^\{([^{}]+)\}$/, value, capture: :all_but_first) do
      [token] -> fetch_binding(bindings, token)
      nil -> {:ok, value}
    end
  end

  defp resolve_value(value, bindings, true) do
    @token_re
    |> Regex.scan(value, capture: :all_but_first)
    |> List.flatten()
    |> Enum.reduce_while({:ok, value}, fn token, {:ok, acc} ->
      case fetch_binding(bindings, token) do
        {:ok, replacement} when is_binary(replacement) ->
          {:cont, {:ok, String.replace(acc, "{#{token}}", replacement)}}

        _ ->
          {:halt, {:error, token}}
      end
    end)
  end

  defp fetch_binding(bindings, token) do
    value = Map.get(bindings, String.to_existing_atom(token))
    if is_nil(value), do: {:error, token}, else: {:ok, value}
  end

  defp read_episode(db, statute, subject) do
    case DB.query(
           db,
           """
           SELECT status, producerKey, occurrence, rewakeCount, claimToken, openedAt, closedAt
           FROM rail_remedy_episodes WHERE statute = ?1 AND subject = ?2
           """,
           [statute, subject]
         ) do
      {:ok,
       [
         [
           status,
           producer_key,
           occurrence,
           rewake_count,
           token,
           opened_at,
           closed_at
         ]
       ]} ->
        %{
          status: status,
          producer_key: producer_key,
          occurrence: occurrence,
          rewake_count: rewake_count,
          claim_token: token,
          opened_at: opened_at,
          closed_at: closed_at
        }

      _ ->
        nil
    end
  end

  defp cas(db, sql, params) do
    case DB.transaction(db, fn txn ->
           Txn.q(txn, sql, params)
           Txn.changes(txn) == 1
         end) do
      {:ok, won?} -> won?
      {:error, error} -> raise error
    end
  end

  defp lifecycle(db, rule, subject, call, result) do
    detail =
      %{
        edge:
          case Map.get(call, :edge, :verb) do
            :turn_end -> "turn-end"
            :row_commit -> "row-commit"
            _ -> "verb"
          end,
        ref: subject,
        action: rule.remedy.action,
        producer_id: result.producer_id,
        outcome: result.outcome,
        origin: call.origin,
        cause: get_in(call, [:transition, :cause]),
        creator: get_in(call, [:transition, :principal]),
        remedy_principal: "remedy:#{rule.name}",
        decision_request_id: Map.get(call.params, :decision_request_id),
        pending_decision_id: Map.get(result, :pending_decision_id)
      }
      |> ErrorDiagnostic.put(Map.get(result, :diagnostic))
      |> JSON.encode!()

    try do
      EventLog.lifecycle(db, "rail_remedy", rule.name, detail)
    rescue
      error ->
        Logger.warning(
          "Rail remedy outcome recording failed (#{ErrorDiagnostic.log_summary(:error, error)})"
        )

        :ok
    catch
      kind, reason ->
        Logger.warning(
          "Rail remedy outcome recording failed (#{lifecycle_failure(kind, reason)})"
        )

        :ok
    end
  end

  defp lifecycle_failure(:exit, {reason, {GenServer, :call, _}}),
    do: lifecycle_failure(:exit, reason)

  defp lifecycle_failure(kind, reason), do: ErrorDiagnostic.log_summary(kind, reason)

  defp prepare_first_recurrence(
         _db,
         %{recurrence_suppression: nil},
         _subject,
         _call,
         _dispatch_key
       ),
       do: :ok

  defp prepare_first_recurrence(db, rule, subject, call, dispatch_key) do
    case RecurrenceSuppression.prepare_first(
           db,
           recurrence_occurrence(rule, subject, call, nil),
           dispatch_key
         ) do
      result when result in [:dispatch, :delivered] -> :ok
      :unavailable -> :ok
      :conflict -> {:error, :recurrence_dispatch_conflict}
    end
  end

  defp record_first_recurrence(
         _db,
         %{recurrence_suppression: nil},
         _subject,
         _call,
         _resolved,
         _producer_id,
         _dispatch_key
       ),
       do: :ok

  defp record_first_recurrence(db, rule, subject, call, resolved, producer_id, dispatch_key) do
    case delivery_target(db, rule.remedy.action, resolved, producer_id) do
      target when is_binary(target) ->
        _ =
          RecurrenceSuppression.record_first(
            db,
            rule.recurrence_suppression,
            recurrence_occurrence(rule, subject, call, target),
            dispatch_key,
            Rules.condition_evidence(
              db,
              call,
              rule.recurrence_suppression.rearm.recovered_when
            )
          )

        :ok

      _ ->
        {:error, :unresolved_delivery_target}
    end
  end

  defp repeat_recurrence(_db, %{recurrence_suppression: nil}, _subject, _call, _target),
    do: :disabled

  defp repeat_recurrence(db, rule, subject, call, target) do
    config = rule.recurrence_suppression

    RecurrenceSuppression.repeat(
      db,
      config,
      recurrence_occurrence(rule, subject, call, target),
      Rules.condition_evidence(db, call, config.rearm.recovered_when),
      Rules.condition_evidence(db, call, config.rearm.recurred_when)
    )
  end

  defp delivery_target(db, "assign", _resolved, assignment_id) do
    case DB.query(db, "SELECT holderKey FROM assignments WHERE id=?1", [assignment_id]) do
      {:ok, [[session_key]]} -> session_key
      _ -> nil
    end
  end

  defp delivery_target(_db, "wake", %{bound_session: session_key}, _producer_id),
    do: session_key

  defp delivery_target(_db, "spawn", _resolved, session_key), do: session_key
  defp delivery_target(_db, _action, _resolved, _producer_id), do: nil

  defp recurrence_occurrence(rule, subject, call, target) do
    params = call.params

    %{
      statute: rule.name,
      target_session: target,
      subject: subject,
      failure_class:
        call[:recurrence_failure_class] || params[:failure_class] || params["failure_class"],
      failure_code:
        call[:recurrence_failure_code] || params[:failure_code] || params["failure_code"],
      receipt_id:
        call[:recurrence_receipt_id] || params[:recurrence_receipt_id] ||
          params["recurrence_receipt_id"],
      sequence:
        call[:recurrence_sequence] || params[:recurrence_sequence] ||
          params["recurrence_sequence"],
      cause: "rail-remedy",
      principal: principal_label(call.principal)
    }
  end

  defp principal_label({:session, key}), do: "session:#{key}"
  defp principal_label({:user, id}), do: "user:#{id}"
  defp principal_label({:process, id}), do: "process:#{id}"
  defp principal_label({:remedy, %{statute: statute}}), do: "remedy:#{statute}"
  defp principal_label(_principal), do: "unknown"

  defp remedy_principal(statute, action, owner),
    do: {:remedy, %{statute: statute, action: action, owner: owner}}

  defp dispatch_key(statute, subject, occurrence),
    do: "rail-dispatch:#{statute}:#{subject}:#{occurrence}"

  defp rewake_key(statute, subject, occurrence, rewake_count),
    do: "rail-rewake:#{statute}:#{subject}:#{occurrence}:#{rewake_count}"

  defp rename_param(map, from, to) do
    case Map.pop(map, from) do
      {nil, map} -> map
      {value, map} -> Map.put(map, to, value)
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp claim_token,
    do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  defp now, do: System.system_time(:millisecond)
end
