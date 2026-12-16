defmodule Tightbeam.HarklightLifecycle do
  @moduledoc false
  alias Tightbeam.{DB, HarklightAccounts, HarklightWakes, NoticeBatcher}
  alias Tightbeam.DB.Txn

  # Additive storage: the original send provenance and captured wake identities
  # remain authoritative. A missing subscription-end row means the original,
  # open subscription; no historical rows need to be inferred or rewritten.
  def ensure_schema(db) do
    DB.execute(db, """
    CREATE TABLE IF NOT EXISTS harklight_command_results (
      opId TEXT PRIMARY KEY,
      outcome TEXT NOT NULL,
      effects TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS harklight_subscription_ends (
      senderId TEXT NOT NULL,
      messageId TEXT NOT NULL,
      handle TEXT NOT NULL,
      opId TEXT NOT NULL,
      replacementId TEXT,
      state TEXT NOT NULL CHECK(state IN ('ended','open')),
      acknowledgment TEXT NOT NULL CHECK(acknowledgment IN ('not_needed','pending','acknowledged','failed')),
      ackEventId TEXT,
      reason TEXT,
      PRIMARY KEY(senderId,messageId)
    );
    CREATE TABLE IF NOT EXISTS harklight_follow_message_ends (
      senderId TEXT NOT NULL,
      messageId TEXT NOT NULL,
      handle TEXT NOT NULL,
      opId TEXT NOT NULL,
      replacementId TEXT,
      endedBySessionKey TEXT,
      endKind TEXT NOT NULL CHECK(endKind IN ('retracted','superseded','terminal')),
      PRIMARY KEY(senderId,messageId)
    );
    CREATE TABLE IF NOT EXISTS harklight_held_terminals (
      handle TEXT NOT NULL,
      eventId TEXT NOT NULL,
      senderId TEXT NOT NULL,
      messageId TEXT NOT NULL,
      rawLine TEXT NOT NULL,
      PRIMARY KEY(handle,eventId)
    );
    CREATE TABLE IF NOT EXISTS harklight_entry_context (
      wakeId TEXT PRIMARY KEY REFERENCES wakes(wakeId),
      statement TEXT NOT NULL
    );
    """)
  end

  def lookup(db, message_id, scope \\ :selector) do
    {:ok, result} = DB.transaction(db, &lookup_in_txn(&1, message_id, scope))
    result
  end

  # An original operation is already qualified. Use the account selection
  # only for item IDs, never for recovery or follow-up by operation UUID.
  def lookup_selected(db, message_id, params) do
    case HarklightAccounts.selected(params) do
      account when is_binary(account) ->
        lookup(db, message_id, :operation) || lookup(db, message_id, {:account, account})

      _ ->
        lookup(db, message_id)
    end
  end

  def lookup_in_txn(txn, message_id, scope \\ :selector) do
    {scope_kind, scope_value} = scope_values(scope)

    case Txn.q(
           txn,
           """
           SELECT s.opId,s.sessionKey,s.payload,s.state,s.handle,s.senderId,s.messageId,r.outcome
           FROM harklight_send_operations s LEFT JOIN harklight_command_results r ON r.opId=s.opId
           WHERE COALESCE(json_extract(s.payload,'$.operation_kind'),'send')<>'change'
             AND (s.opId=?1 OR s.messageId=?1 OR json_extract(s.payload,'$.request.message.message_id')=?1)
             AND ((?2='selector' AND (s.opId=?1 OR COALESCE(json_extract(s.payload,'$.account'),'')=''))
                  OR (?2='operation' AND s.opId=?1)
                  OR (?2='account' AND COALESCE(json_extract(s.payload,'$.account'),'')=?3)
                  OR (?2='handle' AND COALESCE(s.handle,json_extract(s.payload,'$.request.session_handle'))=?3))
           ORDER BY CASE WHEN s.opId=?1 THEN 0 ELSE 1 END,s.createdAt LIMIT 1
           """,
           [message_id, scope_kind, scope_value]
         ) do
      [[op, session, payload, state, handle, sender, message, outcome]] ->
        prepared = JSON.decode!(payload)
        request = prepared["request"] || prepared

        %{
          op_id: op,
          session_key: session,
          payload: payload,
          request: request,
          handle: handle || request["session_handle"],
          sender_id: sender || get_in(request, ["message", "sender_id"]),
          message_id: message || get_in(request, ["message", "message_id"]),
          state: outcome || if(state == "bound", do: "committed", else: "pending"),
          account: prepared["account"]
        }

      [] ->
        nil
    end
  end

  defp scope_values(:selector), do: {"selector", ""}
  defp scope_values(:operation), do: {"operation", ""}
  defp scope_values({:account, account}), do: {"account", account || ""}
  defp scope_values({:handle, handle}), do: {"handle", handle}

  def lookup_change(db, message_id, record \\ nil, account \\ nil) do
    change(db, message_id, record, account, false)
  end

  def lookup_change_by_operation(db, op_id), do: change(db, op_id, nil, nil, true)

  defp change(db, message_id, record, account, operation_only?) do
    case DB.query(
           db,
           """
           SELECT s.opId,s.sessionKey,s.payload,r.outcome
           FROM harklight_send_operations s
           LEFT JOIN harklight_command_results r ON r.opId=s.opId
           WHERE json_extract(s.payload,'$.operation_kind')='change'
             AND (?5=0 OR s.opId=?1)
             AND (s.opId=?1 OR json_extract(s.payload,'$.message_id')=?1
                  OR (?2 IS NOT NULL AND json_extract(s.payload,'$.item_id')=?2))
             AND ((?3 IS NOT NULL AND json_extract(s.payload,'$.handle')=?3)
                  OR (?3 IS NULL AND (s.opId=?1 OR COALESCE(json_extract(s.payload,'$.account'),'')=?4)))
           ORDER BY CASE WHEN r.opId IS NULL THEN 0 ELSE 1 END,s.createdAt DESC,s.opId DESC
           LIMIT 1
           """,
           [
             message_id,
             record && record.message_id,
             record && record.handle,
             account || "",
             if(operation_only?, do: 1, else: 0)
           ]
         ) do
      {:ok, [[op_id, session_key, payload, outcome]]} ->
        prepared = JSON.decode!(payload)

        %{
          op_id: op_id,
          session_key: session_key,
          payload: payload,
          request: prepared["request"],
          command: prepared["command"],
          journal_id: prepared["journal_id"],
          item_id: prepared["item_id"],
          in_reply_to: prepared["in_reply_to"],
          handle: prepared["handle"],
          message_id: prepared["message_id"],
          state: outcome || "pending",
          account: prepared["account"]
        }

      {:ok, []} ->
        nil
    end
  end

  def unresolved_change(db, message_id, record \\ nil, account \\ nil) do
    case lookup_change(db, message_id, record, account) do
      %{state: "pending"} = operation -> operation
      _ -> nil
    end
  end

  def effects_in_txn(txn, op_id) do
    case Txn.q(txn, "SELECT effects FROM harklight_command_results WHERE opId=?1", [op_id]) do
      [[json]] -> decode_effects(JSON.decode!(json))
      [] -> nil
    end
  end

  defp decode_effects(value) when is_list(value), do: Enum.map(value, &decode_effects/1)

  defp decode_effects(value) when is_map(value) do
    keys =
      ~w(wake_effect subscription_effect note supersedes pending_delivery message_id effect reason acknowledgment subscription_state handle event_id session_key follower kind state replacement_id follows)a

    Map.new(value, fn {k, v} ->
      {Enum.find(keys, k, &(Atom.to_string(&1) == k)), decode_effects(v)}
    end)
  end

  defp decode_effects(value), do: value

  def record_result_in_txn(txn, op_id, outcome, effects) do
    Txn.q(txn, "INSERT INTO harklight_command_results(opId,outcome,effects) VALUES(?1,?2,?3)", [
      op_id,
      outcome,
      JSON.encode!(effects)
    ])

    Txn.q(txn, "DELETE FROM harklight_pending_supersedes WHERE opId=?1", [op_id])

    Tightbeam.Wakes.schedule_changed_in_txn(txn, :wake_ready)
    effects
  end

  def record_refused(db, op_id) do
    DB.transaction(db, fn txn ->
      effects_in_txn(txn, op_id) ||
        record_result_in_txn(txn, op_id, "refused", %{wake_effect: "none"})
    end)
  end

  @no_subscription_effect_note "no subscription effect: Tightbeam has no send record for this message, so it changed no wake or subscription"

  def no_subscription_effect_note, do: @no_subscription_effect_note

  def record_change_result(db, record, op_id, command, outcome)
      when command in ["revise", "retract"] and outcome in ["committed", "refused", "failed"] do
    unrecorded? = Map.get(record, :unrecorded, false)

    DB.transaction(db, fn txn ->
      case effects_in_txn(txn, op_id) do
        nil ->
          effects =
            case {command, outcome} do
              # A message Tightbeam has no send record for has no subscription
              # to keep or end; the change went straight to Harklight.
              {_, "committed"} when unrecorded? ->
                %{
                  wake_effect: "none",
                  subscription_effect: "none",
                  note: @no_subscription_effect_note
                }

              {"retract", "committed"} ->
                %{
                  wake_effect: "ended",
                  pending_delivery: end_in_txn(txn, record, op_id, nil, "not_needed")
                }

              {"revise", "committed"} ->
                %{wake_effect: "kept"}

              _ ->
                %{wake_effect: "none"}
            end

          record_result_in_txn(txn, op_id, outcome, effects)

        effects ->
          effects
      end
    end)
  end

  def send_committed_in_txn(txn, session, op_id, payload, result) do
    effects_in_txn(txn, op_id) || begin_send_effects(txn, session, op_id, payload, result)
  end

  defp begin_send_effects(txn, session, op_id, payload, result) do
    prepared = JSON.decode!(payload)
    request = prepared["request"] || prepared
    message = request["message"] || %{}
    response = JSON.decode!(result)
    warnings = response["supersedes_warnings"] || []
    replacement_id = get_in(response, ["message", "item_id"]) || message["message_id"]

    targets =
      Map.new(request["supersedes_targets"] || [], fn [reference, item] -> {reference, item} end)

    ids = Enum.uniq(message["supersedes"] || [])

    # Targets left out of the request because their own send is unresolved.
    unresolved =
      for id <- prepared["unresolved_supersedes"] || [] do
        %{
          message_id: id,
          effect: "unchanged",
          reason:
            "unresolved: that send's outcome is unknown, so it was not superseded; run tightbeam harklight-settle --op-id #{id}, then supersede it again if needed"
        }
      end

    {effects, pending} =
      Enum.map_reduce(ids, [], fn id, pending ->
        item_id = Map.get(targets, id, id)
        warning = Enum.find(warnings, &((&1["item_id"] || &1["message_id"]) == item_id))
        old = lookup_in_txn(txn, id, {:account, prepared["account"]})

        cond do
          is_nil(item_id) ->
            {%{message_id: id, effect: "unchanged", reason: "unknown"}, pending}

          warning ->
            {%{message_id: id, effect: "unchanged", reason: warning["reason"]}, pending}

          is_nil(old) or old.sender_id != message["sender_id"] ->
            {%{message_id: id, effect: "no_subscription"}, pending}

          old.session_key != session ->
            entries =
              end_follows_in_txn(
                txn,
                old,
                op_id,
                replacement_id,
                session,
                "superseded"
              )

            {%{message_id: id, effect: "other_session"}, pending ++ entries}

          true ->
            entries = end_in_txn(txn, old, op_id, replacement_id, "not_needed")

            {%{
               message_id: id,
               effect: "ended",
               acknowledgment: "not_needed",
               subscription_state: "ended"
             }, pending ++ entries}
        end
      end)

    record_result_in_txn(txn, op_id, "committed", %{
      wake_effect: "subscribed",
      supersedes: effects ++ unresolved,
      pending_delivery: pending
    })
  end

  def retract_committed(db, record, op_id) do
    {:ok, effects} =
      DB.transaction(db, fn txn ->
        effects_in_txn(txn, op_id) ||
          record_result_in_txn(txn, op_id, "committed", %{
            wake_effect: "ended",
            pending_delivery: end_in_txn(txn, record, op_id, nil, "not_needed")
          })
      end)

    effects
  end

  defp end_in_txn(txn, record, op_id, replacement, acknowledgment) do
    existing =
      Txn.q(
        txn,
        "SELECT 1 FROM harklight_subscription_ends WHERE senderId=?1 AND messageId=?2 AND handle=?3",
        [
          record.sender_id,
          record.message_id,
          record.handle
        ]
      )

    if existing == [] do
      Txn.q(
        txn,
        """
        INSERT INTO harklight_subscription_ends(senderId,messageId,handle,opId,replacementId,state,acknowledgment)
        VALUES(?1,?2,?3,?4,?5,?6,?7)
        """,
        [
          record.sender_id,
          record.message_id,
          record.handle,
          op_id,
          replacement,
          if(acknowledgment == "pending", do: "open", else: "ended"),
          acknowledgment
        ]
      )

      # The conversation may now have nothing open.
      Txn.handoff(txn, HarklightWakes, {:conversation_ended, record.handle})
    end

    end_follows_in_txn(
      txn,
      record,
      op_id,
      replacement,
      record.session_key,
      if(replacement, do: "superseded", else: "retracted")
    )
  end

  defp end_follows_in_txn(txn, record, op_id, replacement, ended_by, end_kind) do
    now = System.system_time(:millisecond)

    Txn.q(
      txn,
      """
      UPDATE harklight_wake_follows SET state='ended',endedAt=?3
      WHERE senderId=?1 AND messageId=?2 AND kind='message' AND state='open'
        AND (?4<>'superseded' OR sessionKey=?5) AND handle=?6
      """,
      [record.sender_id, record.message_id, now, end_kind, ended_by, record.handle]
    )

    Txn.q(
      txn,
      """
      INSERT INTO harklight_follow_message_ends(senderId,messageId,handle,opId,replacementId,endedBySessionKey,endKind)
      VALUES(?1,?2,?3,?4,?5,?6,?7)
      ON CONFLICT(handle,senderId,messageId) DO UPDATE SET
        handle=excluded.handle,opId=excluded.opId,replacementId=excluded.replacementId,
        endedBySessionKey=excluded.endedBySessionKey,endKind=excluded.endKind
      """,
      [record.sender_id, record.message_id, record.handle, op_id, replacement, ended_by, end_kind]
    )

    pending_deliveries_in_txn(txn, record, replacement)
  end

  def end_message_follows_in_txn(txn, sender_id, message_id, handle, event_id) do
    Txn.q(
      txn,
      "UPDATE harklight_wake_follows SET state='ended',endedAt=?3 WHERE senderId=?1 AND messageId=?2 AND kind='message' AND state='open' AND handle=?4",
      [sender_id, message_id, System.system_time(:millisecond), handle]
    )

    Txn.q(
      txn,
      """
      INSERT INTO harklight_follow_message_ends(senderId,messageId,handle,opId,replacementId,endedBySessionKey,endKind)
      VALUES(?1,?2,?3,?4,NULL,NULL,'terminal')
      ON CONFLICT(handle,senderId,messageId) DO NOTHING
      """,
      [sender_id, message_id, handle, "terminal:" <> event_id]
    )

    :ok
  end

  def supersede_caller_in_txn(txn, sender_id, message_id, handle) do
    case Txn.q(
           txn,
           "SELECT endedBySessionKey FROM harklight_follow_message_ends WHERE senderId=?1 AND messageId=?2 AND handle=?3 AND endKind='superseded'",
           [sender_id, message_id, handle]
         ) do
      [[session_key]] -> session_key
      _ -> nil
    end
  end

  def message_follow_end_kind_in_txn(txn, sender_id, message_id, handle) do
    case Txn.q(
           txn,
           "SELECT endKind FROM harklight_follow_message_ends WHERE senderId=?1 AND messageId=?2 AND handle=?3",
           [sender_id, message_id, handle]
         ) do
      [[end_kind]] -> end_kind
      _ -> nil
    end
  end

  defp pending_deliveries_in_txn(txn, record, replacement) do
    statement =
      if replacement,
        do:
          "This entry was received before message #{record.message_id} was superseded by #{replacement}.",
        else: "This entry was received before message #{record.message_id} was retracted."

    Txn.q(
      txn,
      """
      SELECT COALESCE(d.wakeId,e.wakeId),e.handle,e.eventId,
             COALESCE(d.currentRecipientSessionKey,d.sessionKey,w.sessionKey,h.sessionKey)
      FROM harklight_wake_entries e
      JOIN harklight_wake_handles h ON h.handle=e.handle
      LEFT JOIN harklight_wake_deliveries d ON d.handle=e.handle AND d.eventId=e.eventId
      LEFT JOIN wakes w ON w.wakeId=e.wakeId
      WHERE e.senderId=?1 AND e.messageId=?2 AND e.handle=?3
      ORDER BY e.feedCursor,COALESCE(d.currentRecipientSessionKey,d.sessionKey,w.sessionKey,h.sessionKey)
      """,
      [record.sender_id, record.message_id, record.handle]
    )
    |> Enum.flat_map(fn [wake, handle, event, session_key] ->
      delivered =
        NoticeBatcher.source_delivery_turns_in_txn(txn, wake)
        |> Enum.any?(fn [_, status, _] -> status != "queued" end)

      if delivered do
        []
      else
        Txn.q(
          txn,
          "INSERT INTO harklight_entry_context(wakeId,statement) VALUES(?1,?2) ON CONFLICT(wakeId) DO NOTHING",
          [wake, statement]
        )

        [
          %{
            message_id: record.message_id,
            handle: handle,
            event_id: event,
            session_key: session_key
          }
        ]
      end
    end)
    |> Enum.uniq_by(&{&1.event_id, &1.session_key})
  end

  # The claim transaction is the final presentation boundary, shared with
  # command commits. Even an already sealed envelope gets its context before
  # the recipient receives it; no correction wake or second entry is created.
  def decorate_turn_in_txn(txn, "w_nb_" <> _ = wake_id, prompt),
    do:
      decorate_sources_in_txn(txn, NoticeBatcher.carrier_source_ids_in_txn(txn, wake_id), prompt)

  def decorate_turn_in_txn(txn, wake_id, prompt) when is_binary(wake_id),
    do: decorate_sources_in_txn(txn, [wake_id], prompt)

  def decorate_turn_in_txn(_txn, _wake_id, prompt), do: prompt

  defp decorate_sources_in_txn(txn, ids, prompt) do
    statements =
      ids
      |> Enum.filter(&String.starts_with?(&1, "w_harklight_"))
      |> Enum.flat_map(fn id ->
        Txn.q(txn, "SELECT statement FROM harklight_entry_context WHERE wakeId=?1", [id])
        |> List.flatten()
      end)

    {prompt, clauses} = postclose_chat_clauses_in_txn(txn, ids, prompt)
    statements = statements ++ clauses

    if statements == [], do: prompt, else: prompt <> "\n\n" <> Enum.join(statements, "\n")
  end

  # Chat stays possible for ten minutes after a message closes; Harklight
  # refuses it after that. The Server marks each person chat it delivers after
  # the close with `chat_window`. The minutes left are computed from its
  # `closes_at_ms` each time a turn carrying the chat is claimed, in the Agent
  # CLI's words. A retry (`wr_`) resolves to the chat's original wake, and a
  # clause an earlier claim left in a reused prompt is replaced, not kept.
  @postclose_chat_clause ~r/\n*^This chat was sent after the message closed\. Chat closes in \d+ minutes?; to continue after that, send a new Harklight\.$/m

  defp postclose_chat_clauses_in_txn(txn, ids, prompt) do
    ids =
      Enum.filter(
        ids,
        &(String.starts_with?(&1, "w_harklight_") or String.starts_with?(&1, "wr_"))
      )

    if ids != [] do
      now = System.system_time(:millisecond)

      clauses =
        Enum.flat_map(ids, fn id ->
          case Txn.q(
                 txn,
                 """
                 SELECT json_extract(e.rawLine,'$.entry.chat_window.closes_at_ms')
                 FROM harklight_wake_entries e
                 LEFT JOIN harklight_wake_deliveries d ON d.handle=e.handle AND d.eventId=e.eventId
                 WHERE e.entryKind='discussion' AND e.entryAuthor='person'
                   AND ?1 IN (e.wakeId,d.wakeId)
                 LIMIT 1
                 """,
                 [original_wake_id_in_txn(txn, id)]
               ) do
            [[closes_at]] when is_integer(closes_at) ->
              minutes = max(0, div(closes_at - now + 59_999, 60_000))

              [
                "This chat was sent after the message closed. Chat closes in #{minutes} " <>
                  "#{if minutes == 1, do: "minute", else: "minutes"}; to continue after that, send a new Harklight."
              ]

            _ ->
              []
          end
        end)

      if clauses == [],
        do: {prompt, []},
        else: {Regex.replace(@postclose_chat_clause, prompt, ""), clauses}
    else
      {prompt, []}
    end
  end

  defp original_wake_id_in_txn(txn, "wr_" <> _ = id) do
    case Txn.q(txn, "SELECT rootWakeId FROM wake_retry_attempts WHERE wakeId=?1", [id]) do
      [[root]] -> root
      [] -> id
    end
  end

  defp original_wake_id_in_txn(_txn, id), do: id

  # A terminal can precede its send response. Hold only a possible own closing
  # terminal until the stored outcome distinguishes it from another sender's
  # operation. A refused/closed target releases the real terminal unchanged.
  def hold_terminal_in_txn?(txn, handle, sender, message, event_id, line) do
    entry = JSON.decode!(line)["entry"]

    if entry["kind"] == "terminal" and entry["terminal_state"] == "superseded" do
      pending =
        Txn.q(
          txn,
          "SELECT 1 FROM harklight_pending_supersedes p
          JOIN harklight_send_operations s ON s.opId=p.opId
          WHERE p.senderId=?1 AND p.messageId=?2
            AND COALESCE(json_extract(s.payload,'$.account'),'')=
                COALESCE((SELECT json_extract(o.payload,'$.account') FROM harklight_send_operations o
                          WHERE o.handle=?3 AND o.state='bound' ORDER BY o.createdAt LIMIT 1),'')
          LIMIT 1",
          [sender, message, handle]
        ) != []

      if pending do
        Txn.q(
          txn,
          "INSERT INTO harklight_held_terminals(handle,eventId,senderId,messageId,rawLine) VALUES(?1,?2,?3,?4,?5) ON CONFLICT(handle,eventId) DO NOTHING",
          [handle, event_id, sender, message, line]
        )

        true
      else
        false
      end
    else
      false
    end
  end

  # A held terminal must not be overtaken by later entries on its handle.
  # Releasing it can create its wake later than those entries, so retain feed
  # order within that handle without changing the order of unrelated notices.
  def ready_sources_in_txn(txn, ids) do
    tagged =
      Enum.map(ids, fn id ->
        if String.starts_with?(id, "w_harklight_") do
          case Txn.q(
                 txn,
                 """
                 SELECT e.handle,e.feedCursor
                 FROM harklight_wake_entries e
                 LEFT JOIN harklight_wake_deliveries d ON d.handle=e.handle AND d.eventId=e.eventId
                 WHERE e.wakeId=?1 OR d.wakeId=?1
                 LIMIT 1
                 """,
                 [id]
               ) do
            [[handle, cursor]] -> {id, handle, cursor}
            [] -> {id, nil, nil}
          end
        else
          {id, nil, nil}
        end
      end)

    ready =
      Enum.reject(tagged, fn {_id, handle, cursor} ->
        is_binary(handle) and
          Txn.q(
            txn,
            """
            SELECT 1 FROM harklight_held_terminals t
            WHERE t.handle=?1 AND json_extract(t.rawLine, '$.feed_cursor')<?2
              AND NOT EXISTS (SELECT 1 FROM harklight_subscription_ends e WHERE e.senderId=t.senderId AND e.messageId=t.messageId AND e.handle=t.handle)
              AND NOT EXISTS (SELECT 1 FROM harklight_wake_entries e WHERE e.handle=t.handle AND e.eventId=t.eventId)
              AND NOT EXISTS (SELECT 1 FROM harklight_wake_suppressed_entries e WHERE e.handle=t.handle AND e.eventId=t.eventId)
            LIMIT 1
            """,
            [handle, cursor]
          ) != []
      end)

    groups =
      ready
      |> Enum.reject(fn {_, h, _} -> is_nil(h) end)
      |> Enum.group_by(&elem(&1, 1))
      |> Map.new(fn {h, entries} -> {h, Enum.sort_by(entries, &elem(&1, 2))} end)

    {ordered, _} =
      Enum.map_reduce(ready, groups, fn
        {id, nil, _}, groups ->
          {id, groups}

        {_, handle, _}, groups ->
          [{id, _, _} | rest] = Map.fetch!(groups, handle)
          {id, Map.put(groups, handle, rest)}
      end)

    ordered
  end

  def held_in_txn?(txn, handle, event) do
    Txn.q(txn, "SELECT 1 FROM harklight_held_terminals WHERE handle=?1 AND eventId=?2", [
      handle,
      event
    ]) != []
  end

  def process_terminals(db, _opts \\ []) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT t.handle,t.eventId,t.rawLine FROM harklight_held_terminals t
        LEFT JOIN harklight_subscription_ends e ON e.senderId=t.senderId AND e.messageId=t.messageId AND e.handle=t.handle
        WHERE (e.messageId IS NULL OR e.replacementId IS NOT NULL)
          AND NOT EXISTS (SELECT 1 FROM harklight_wake_entries w WHERE w.handle=t.handle AND w.eventId=t.eventId)
          AND NOT EXISTS (SELECT 1 FROM harklight_wake_suppressed_entries w WHERE w.handle=t.handle AND w.eventId=t.eventId)
        ORDER BY json_extract(t.rawLine, '$.feed_cursor')
        """
      )

    Enum.each(rows, fn [handle, _event, line] -> HarklightWakes.capture_line(db, handle, line) end)

    :ok
  end

  def refresh_acknowledgments_result(effects, db), do: refresh_acknowledgments(db, effects)

  def refresh_acknowledgments(db, effects) do
    source = lookup(db, effects[:op_id])

    Map.update(effects, :supersedes, [], fn targets ->
      Enum.map(targets, fn target ->
        if target.effect == "ended" do
          record =
            lookup(
              db,
              target.message_id,
              if(source, do: {:account, source.account}, else: :selector)
            )

          case DB.query(
                 db,
                 "SELECT acknowledgment,state,reason FROM harklight_subscription_ends WHERE messageId=?1 AND handle=?2",
                 [record && record.message_id, record && record.handle]
               ) do
            {:ok, [[ack, state, reason]]} ->
              Map.merge(target, %{
                acknowledgment: ack,
                subscription_state: state,
                reason: reason,
                follows: follows_for_message(db, record.message_id, record.handle)
              })

            _ ->
              target
          end
        else
          target
        end
      end)
    end)
  end

  defp follows_for_message(db, message_id, selected_handle) do
    case DB.query(
           db,
           "SELECT handle FROM harklight_wake_requests WHERE messageId=?1 AND handle=?2 LIMIT 1",
           [message_id, selected_handle]
         ) do
      {:ok, [[handle]]} ->
        case DB.query(
               db,
               "SELECT sessionKey,kind,messageId,state FROM harklight_wake_follows WHERE handle=?1 AND (kind='conversation' OR messageId=?2) ORDER BY createdAt,followId",
               [handle, message_id]
             ) do
          {:ok, rows} ->
            Enum.map(rows, fn [follower, kind, followed_message, state] ->
              %{
                follower: follower,
                kind: kind,
                message_id: if(followed_message == "", do: nil, else: followed_message),
                state: state
              }
            end)

          _ ->
            []
        end

      _ ->
        []
    end
  end

  # `follows` is :keep where the conversation may be followed again for a row
  # that arrives after it finished: its followers are then still its followers.
  def complete_in_txn(txn, handle, follows \\ :end) do
    Txn.q(
      txn,
      "UPDATE harklight_subscription_ends SET state='ended',acknowledgment=CASE WHEN acknowledgment='pending' AND ackEventId IS NULL THEN 'not_needed' ELSE acknowledgment END WHERE handle=?1",
      [handle]
    )

    if follows == :end do
      Txn.q(
        txn,
        "UPDATE harklight_wake_follows SET state='ended',endedAt=?2 WHERE handle=?1 AND state='open'",
        [handle, System.system_time(:millisecond)]
      )
    end
  end
end
