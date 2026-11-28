defmodule Tightbeam.Transcript do
  @moduledoc """
  Read the client-visible conversation out of the substrate's OWN rows —
  `messages` joined to `turns`, independent of `sessions.clearedThroughSeq`. A pure
  read: no table, no column, no emission of its own (spec transcript-verb-v1).

  Not the harness transcript file. The conversation is already substrate truth
  (an accepted prompt commits its echo and its turn in one transaction), the
  rows live on the gateway even when the session's harness does not, and rows
  filter per session against owner/admin where a file path cannot.

  SCOPE: prompts, replies, and their linkage — the same rows the client renders.
  NOT the agent's tool calls or thinking; the persisted message shape holds
  conversation fields, not either of those. "What did the agent DO" is
  `work-item-trace` plus forensics.

  Two entry points, never one that guesses (Flynn ruling): `session_key` is
  retrieval, `name` is LOOKUP that returns a candidate CHOICE and never content.

  Ordering is `messages.seq` — `INTEGER PRIMARY KEY AUTOINCREMENT` — everywhere.
  `id` is random and `timestamp` can tie or regress, so neither may order a page.
  """

  alias Tightbeam.{DB, Org}

  @default_limit 50
  @max_limit 500

  @doc "The default page size when the caller names none."
  @spec default_limit() :: pos_integer()
  def default_limit, do: @default_limit

  @doc "The hard cap: a larger request is clamped, never refused."
  @spec max_limit() :: pos_integer()
  def max_limit, do: @max_limit

  @doc """
  Retrieval (`session_key`) or name lookup (`name`), per the call's params.

  Returns the pinned page/candidate map, or a `%{code: …}` error map — which is
  what makes an authorization refusal a Dispatch denial rather than a result.
  """
  @spec read(DB.server(), map()) :: map()
  def read(db, call) do
    case mode(call.params) do
      {:session, key} -> retrieve(db, key, call.params, call.principal)
      {:name, name} -> lookup(db, name, call.principal)
      {:error, error} -> error
    end
  rescue
    # Authorization ran first (it reads session rows, not payloads).
    e in Tightbeam.ColdHistory.Unavailable ->
      %{code: "history_archive_unavailable", message: Exception.message(e)}
  end

  ## Mode and cursor selection — both pairs are mutually exclusive

  defp mode(params) do
    session = string_param(params, :session_key)
    name = string_param(params, :name)

    cond do
      session && name ->
        {:error, invalid("--session and --name are mutually exclusive")}

      session ->
        {:session, session}

      name ->
        {:name, name}

      true ->
        {:error, invalid("transcript requires --session <sessionKey> or --name <displayName>")}
    end
  end

  defp cursor(params) do
    before_id = string_param(params, :before)
    after_id = string_param(params, :after)

    cond do
      before_id && after_id -> {:error, invalid("--before and --after are mutually exclusive")}
      before_id -> {:before, before_id}
      after_id -> {:after, after_id}
      true -> :tail
    end
  end

  # Above the cap the request is CLAMPED, and the clamp is observable in the
  # returned count. A value that is not a positive integer takes the default.
  defp limit(params) do
    case params[:limit] do
      n when is_integer(n) and n > 0 -> min(n, @max_limit)
      _ -> @default_limit
    end
  end

  ## Retrieval

  # Session STATE never gates retrieval: `Org.get/2` fetches by key with no state
  # predicate, and an authorized caller can read a retired session.
  defp retrieve(db, session_key, params, principal) do
    caller = caller(db, principal)
    session = Org.get(db, session_key)

    if session && readable?(caller, session) do
      case cursor(params) do
        {:error, error} ->
          error

        selection ->
          case filters(params) do
            {:ok, filters} -> page(db, session, selection, limit(params), filters)
            {:error, error} -> error
          end
      end
    else
      # An unknown key and a session this caller may not read are the same answer.
      not_found()
    end
  end

  defp page(db, session, selection, limit, filters) do
    case resolve_cursor(db, session.session_key, selection) do
      {:error, error} ->
        error

      {:ok, bound} ->
        entries = select(db, session.session_key, bound, limit, filters)
        flags = flags(db, session.session_key, bound, entries, filters)

        %{
          session_key: session.session_key,
          display_name: session.display_name,
          messages: entries,
          oldest_id: (entries != [] && List.first(entries).id) || nil,
          newest_id: (entries != [] && List.last(entries).id) || nil,
          has_more_before: flags.before,
          has_more_after: flags.after
        }
    end
  end

  # The boundary marks an agent-context restart, not a transcript range. Any
  # retained row in this session can anchor a page before or after it.
  defp resolve_cursor(_db, _session_key, :tail), do: {:ok, :tail}

  defp resolve_cursor(db, session_key, {direction, id}) do
    case cursor_seq(db, session_key, id) do
      nil -> {:error, cursor_not_found()}
      seq -> {:ok, {direction, seq}}
    end
  end

  defp cursor_seq(db, session_key, id) do
    {:ok, rows} = DB.query(db, "SELECT seq, sessionKey FROM messages WHERE id = ?1", [id])

    case rows do
      # A nonexistent id and an id belonging to another session are one answer.
      [[seq, ^session_key]] -> seq
      _ -> nil
    end
  end

  ## Range selection — every mode selects from the full session history

  defp filters(params) do
    roles = Map.get(params, :roles, [])
    no_notices = Map.get(params, :no_notices, false)

    with true <-
           is_list(roles) and Enum.all?(roles, &(&1 in ["user", "assistant", "system", "tool"])),
         true <- is_boolean(no_notices),
         {:ok, since} <- parse_since(Map.get(params, :since)) do
      {:ok, %{roles: roles, no_notices: no_notices, since: since}}
    else
      {:error, _} = error -> error
      _ -> {:error, invalid("invalid transcript roles or noNotices filter")}
    end
  end

  defp parse_since(nil), do: {:ok, nil}

  defp parse_since(value) when is_binary(value) do
    case Regex.run(~r/^(\d+)([smhd])$/, value) do
      [_, count, unit] ->
        seconds =
          String.to_integer(count) *
            Map.fetch!(%{"s" => 1, "m" => 60, "h" => 3600, "d" => 86400}, unit)

        since = System.system_time(:millisecond) - seconds * 1000

        if since >= -9_223_372_036_854_775_808 and since <= 9_223_372_036_854_775_807,
          do: {:ok, since},
          else: {:error, invalid("--since duration exceeds the supported timestamp range")}

      _ ->
        case DateTime.from_iso8601(value) do
          {:ok, time, _offset} ->
            {:ok, DateTime.to_unix(time, :millisecond)}

          _ ->
            {:error,
             invalid(
               "--since requires an ISO 8601 time with timezone or a duration such as 30m, 2h, 1d"
             )}
        end
    end
  end

  defp parse_since(_), do: {:error, invalid("invalid --since time")}

  # All value-bearing predicates are bound parameters. Reuse them for page flags.
  defp filter_sql(filters) do
    role_sql =
      if filters.roles == [],
        do: "",
        else: " AND m.role IN (" <> Enum.map_join(filters.roles, ",", fn _ -> "?" end) <> ")"

    notice_sql =
      if filters.no_notices,
        do: " AND NOT (m.role = 'user' AND COALESCE(m.sender, '') = 'process:tightbeam'
          AND NOT EXISTS (
            SELECT 1 FROM turns nt
            JOIN notice_batches nb ON nb.deliveryWakeId = nt.wakeId
            JOIN notice_batch_members nm ON nm.batchId = nb.batchId
            WHERE nt.messageId = m.id AND nm.state = 'included'
              AND nm.senderPrincipal NOT LIKE 'process:%'
          ))",
        else: ""

    since_sql = if filters.since == nil, do: "", else: " AND m.timestamp >= ?"

    {role_sql <> notice_sql <> since_sql,
     filters.roles ++ if(filters.since == nil, do: [], else: [filters.since])}
  end

  defp select(db, session_key, bound, limit, filters) do
    {sql, values} = filter_sql(filters)

    {range, cursor_values, order} =
      case bound do
        :tail -> {"", [], "DESC"}
        {:before, seq} -> {" AND m.seq < ?", [seq], "DESC"}
        {:after, seq} -> {" AND m.seq > ?", [seq], "ASC"}
      end

    entries =
      rows(
        db,
        sql <> range <> " ORDER BY m.seq " <> order <> " LIMIT ?",
        [session_key] ++ values ++ cursor_values ++ [limit]
      )

    if order == "DESC", do: Enum.reverse(entries), else: entries
  end

  # The pinned turn join: a `user` entry joins on `turns.messageId = entry.id`, an
  # `assistant` entry on `turns.messageId = entry.replyToMessageId` (no turn when
  # that link is null). `turns.messageId` has no UNIQUE constraint; the 0-or-1
  # relationship rests on the production write invariant that
  # `Gateway.deliver_prompt_in_txn/5` is the sole turn-bearing enqueue path, which
  # a source-structure test pins.
  defp rows(db, range_sql, params) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT m.id, m.timestamp, m.role, m.sender, m.content, #{Tightbeam.ColdHistory.members_sql("messages", "m.id")}, m.attachments,
               m.replyToMessageId, t.seq, t.model, t.thinkingLevel, t.modelContext,
               t.harness, t.assignmentId, t.jobRef
        FROM messages AS m
        LEFT JOIN turns AS t
          ON t.messageId = CASE m.role WHEN 'user' THEN m.id ELSE m.replyToMessageId END
        WHERE m.sessionKey = ?1 #{range_sql}
        """,
        params
      )

    Enum.map(rows, &entry/1)
  end

  defp entry([
         id,
         at,
         role,
         sender,
         content,
         cold_members,
         attachments,
         reply_to_message_id,
         turn_seq,
         model,
         effort,
         model_context,
         harness,
         assignment_id,
         job_ref
       ]) do
    %{
      id: id,
      at: at,
      role: role,
      sender: sender,
      content: Tightbeam.ColdHistory.resolve("messages", id, "content", content, cold_members),
      attachments: JSON.decode!(attachments),
      reply_to_message_id: reply_to_message_id,
      turn_seq: turn_seq,
      model: model,
      context: model_context,
      effort: effort,
      harness: harness,
      assignment_id: assignment_id,
      job_ref: job_ref
    }
  end

  ## Page flags — computed over the full session history

  defp flags(db, session_key, bound, [], filters) do
    # An empty page reports the direction it could still travel, so a caller is
    # never told history exists that it can never page to.
    visible? = visible_any?(db, session_key, filters)

    case bound do
      :tail -> %{before: false, after: false}
      {:before, _seq} -> %{before: false, after: visible?}
      {:after, _seq} -> %{before: visible?, after: false}
    end
  end

  defp flags(db, session_key, _bound, entries, filters) do
    oldest = List.first(entries).id
    newest = List.last(entries).id

    %{
      before: neighbor?(db, session_key, "<", oldest, filters),
      after: neighbor?(db, session_key, ">", newest, filters)
    }
  end

  defp visible_any?(db, session_key, filters) do
    {sql, values} = filter_sql(filters)

    {:ok, [[count]]} =
      DB.query(
        db,
        "SELECT EXISTS(SELECT 1 FROM messages AS m WHERE m.sessionKey = ?1" <> sql <> " LIMIT 1)",
        [session_key] ++ values
      )

    count > 0
  end

  defp neighbor?(db, session_key, comparison, id, filters) do
    {sql, values} = filter_sql(filters)

    {:ok, [[count]]} =
      DB.query(
        db,
        "SELECT EXISTS(SELECT 1 FROM messages AS m WHERE m.sessionKey = ?1" <>
          sql <>
          " AND m.seq #{comparison} (SELECT seq FROM messages WHERE id = ?) LIMIT 1)",
        [session_key] ++ values ++ [id]
      )

    count > 0
  end

  ## Name lookup — a CHOICE, never content

  defp lookup(db, name, principal) do
    caller = caller(db, principal)

    candidates =
      db
      |> candidate_rows(name)
      |> Enum.filter(&readable?(caller, &1))
      |> Enum.map(
        &Map.take(&1, [:session_key, :display_name, :state, :owner_user_id, :last_activity_at])
      )

    %{candidates: candidates}
  end

  # `lastActivityAt` is the timestamp of the session's highest message seq, or
  # the session's own createdAt when it has none. Ordering by it is
  # BEST-EFFORT DISPLAY DATA — a stored timestamp can tie or regress — which is
  # why the seq-only discipline governs entries and not this ranking.
  defp candidate_rows(db, name) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT s.sessionKey, s.displayName, s.state, s.ownerUserId,
               COALESCE(
                 (SELECT m.timestamp FROM messages AS m
                  WHERE m.sessionKey = s.sessionKey
                  ORDER BY m.seq DESC LIMIT 1),
                 s.createdAt
               ) AS lastActivityAt
        FROM sessions AS s
        WHERE lower(s.displayName) LIKE lower(?1) ESCAPE '\\'
        ORDER BY lastActivityAt DESC, s.sessionKey ASC
        """,
        ["%" <> escape_like(name) <> "%"]
      )

    Enum.map(rows, fn [key, display_name, state, owner, last_activity_at] ->
      %{
        session_key: key,
        display_name: display_name,
        state: state,
        owner_user_id: owner,
        last_activity_at: last_activity_at
      }
    end)
  end

  # `%` and `_` in the caller's name are LITERAL, never wildcards.
  defp escape_like(name) do
    name
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  ## Authorization — session owner or admin, resolved once per call

  defp caller(db, {:user, user}) do
    case DB.query(db, "SELECT isAdmin FROM users WHERE userId = ?1", [user]) do
      {:ok, [[admin]]} -> %{owner: user, admin: admin == 1}
      _ -> %{owner: user, admin: false}
    end
  end

  defp caller(db, {:session, session_key}) do
    case DB.query(
           db,
           """
           SELECT u.userId, u.isAdmin
           FROM sessions AS s
           JOIN users AS u ON u.userId = s.ownerUserId
           WHERE s.sessionKey = ?1
           """,
           [session_key]
         ) do
      {:ok, [[owner, admin]]} -> %{owner: owner, admin: admin == 1}
      _ -> nil
    end
  end

  defp caller(_db, {:process, _name}), do: %{owner: nil, admin: true}

  defp caller(_db, _principal), do: nil

  defp readable?(nil, _session), do: false
  defp readable?(%{admin: true}, _session), do: true
  defp readable?(%{owner: owner}, session), do: owner == session.owner_user_id

  ## Errors — the two not_found bodies are each byte-identical across their cases

  defp not_found, do: %{code: "not_found", message: "session not found"}
  defp cursor_not_found, do: %{code: "not_found", message: "cursor message not found"}
  defp invalid(message), do: %{code: "invalid", message: message}

  defp string_param(params, key) do
    case params[key] do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end
end
