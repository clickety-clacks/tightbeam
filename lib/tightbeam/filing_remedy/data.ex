defmodule Tightbeam.FilingRemedy.Data do
  @moduledoc """
  Follow-up kind `filing-remedy`: a remedy owed when a decision request is
  filed, stored as data and carried out after the filing commits.

  `Tightbeam.FilingRemedy` writes the same remedy as a closure row (format 1)
  and is left exactly as released, so closure rows parked by earlier builds
  keep their module checksum and still resume. Row-commit evaluation writes
  through this module instead only while `TIGHTBEAM_FOLLOW_UP_DATA_ROWS` is on.
  Both carry a remedy out the same way; this one finds its statute again in
  the installed law each time it runs.

  Facts, version 1: the statute's source-qualified selector
  (`Tightbeam.Rules.remedy_selector/1`), a digest of its operative definition,
  the decision request id, and the row-commit call's verb, origin, principal,
  params, owner and transition. Nothing names a module, so an edit to the
  remedy modules or an upgrade does not strand a parked remedy.

  * Statute missing (law is loaded but the selector's exact source has no
    row-commit remedy statute covering the call's verb, including a withdrawn
    saved rule or saved rules while they are disabled; a same-named statute
    from another role or source never stands in): the remedy is kept and
    checked again hourly, without spending attempts. Each check is logged,
    recorded as a `filing_remedy_statute_missing` lifecycle event and counted
    on the recognition event path. A refused event write never spends an
    attempt or flags the remedy: its error class is logged with the row id,
    the remedy is still kept, and the event is written again on the next
    hourly check. If the statute returns before then, that log line is the
    only record of the missing period.
  * Statute changed since the remedy was owed, including a new revision of the
    same saved rule: a `filing_remedy_statute_changed` lifecycle event is
    recorded first, then the remedy fires under the installed statute. If the
    event cannot be recorded, nothing fires and the run is retried. The filing
    already matched when it committed, so conditions are not evaluated again.
    An occurrence whose episode was already opened keeps that episode's
    identity, so a retry finds its own claim or settled producer instead of
    opening another.

  A run commits its own effects, so it runs outside a transaction and is at
  least once; the `rail_remedy_episodes` lease and producer identity keep a
  repeated run from firing twice in one episode.
  """

  @behaviour Tightbeam.Recognition.Kind

  require Logger

  alias Tightbeam.{
    DB,
    EventLog,
    RailRemedy,
    Recognition,
    RuleRuntime,
    Rules,
    SchedulerMisses,
    Wakes
  }

  alias Tightbeam.DB.Txn
  alias Tightbeam.Recognition.TransitionCodec

  @lease_ms 60_000
  @missing_statute_recheck_ms 60 * 60_000
  # The parts of a statute that decide what its remedy does.
  @operative_fields [
    :verbs,
    :edges,
    :effect,
    :conditions,
    :remedy,
    :recurrence_suppression,
    :external_producer
  ]

  @doc "Owe a filing remedy as a data row, as `Tightbeam.FilingRemedy.enqueue_in_txn/3` owes a closure."
  def enqueue_in_txn(%Txn{} = txn, rule, call) do
    request_id = Map.get(call.params, :decision_request_id)

    unless is_binary(request_id),
      do: raise("filing remedy #{rule.name} has no decision request binding")

    case Txn.q(
           txn,
           "SELECT status,producerKey FROM rail_remedy_episodes WHERE statute=?1 AND subject=?2",
           [rule.name, request_id]
         ) do
      [[status, key]] when status in ["live", "closed"] and is_binary(key) ->
        :ok

      [[status, nil]] when status in ["live", "closed"] ->
        raise "filing remedy #{rule.name} has a settled episode without producer identity"

      _ ->
        # The same dedupe id as the closure row, so either format already
        # pending for this filing stays the only one.
        Recognition.record(txn, __MODULE__, {rule, request_id, call}, [],
          id: occurrence_id(rule.name, request_id),
          next_at: now()
        )

        :ok
    end
  end

  @impl true
  def kind, do: "filing-remedy"

  @impl true
  def version, do: 1

  @impl true
  def describe({rule, request_id, %{edge: :row_commit} = call}, _transitions) do
    {:owe, "decision_request:#{request_id}",
     %{
       "statute" => Rules.remedy_selector(rule),
       "statuteDigest" => statute_digest(rule),
       "requestId" => request_id,
       "call" => %{
         "verb" => call.verb,
         "origin" => call.origin,
         "principal" => encode_principal(call.principal),
         "params" => TransitionCodec.encode_map!(call.params),
         "predicateOwnerUserId" => call.predicate_owner_user_id,
         "transition" => TransitionCodec.encode_map!(call.transition)
       }
     }}
  end

  @impl true
  def run(db, id, 1, %{
        "statute" => statute,
        "statuteDigest" => digest,
        "requestId" => request_id,
        "call" => call
      })
      when is_map(statute) and is_binary(digest) and is_binary(request_id) do
    # Until law loads, a missing statute means nothing; wait for it as before.
    unless RuleRuntime.loaded?() and handlers(db),
      do: raise(Wakes.RuleEvaluationUnavailable)

    call = decode_call(call)

    case Rules.row_commit_remedy(db, statute, call.verb) do
      nil ->
        statute_missing(db, id, statute_label(statute), request_id, call.verb)

      rule ->
        # Recorded before the remedy fires; a refusal raises, so nothing fires
        # and the row is retried.
        if statute_digest(rule) != digest,
          do:
            EventLog.lifecycle(
              db,
              "filing_remedy_statute_changed",
              statute_label(statute),
              JSON.encode!(%{request_id: request_id, verb: call.verb})
            )

        resume(db, established_identity(db, statute, rule, request_id), request_id, call)
    end
  end

  # A filing occurrence keeps the episode its first claim opened, even when its
  # saved statute has a newer revision now: episodes are keyed by the compiled
  # name, which for a saved rule carries the revision. Without a claim yet, the
  # occurrence takes the installed revision's name. Installed law names carry no
  # revision.
  defp established_identity(
         db,
         %{"source" => "saved", "role" => role, "name" => name},
         rule,
         request_id
       ) do
    prefix = "saved:#{role}/#{name}@"

    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT statute FROM rail_remedy_episodes
        WHERE subject=?1 AND substr(statute,1,?3)=?2
        ORDER BY openedAt DESC
        """,
        [request_id, prefix, length(String.codepoints(prefix))]
      )

    # The rest of the name must be a revision or content digest, so a saved
    # rule whose own name extends this one never matches.
    case Enum.find(List.flatten(rows), fn statute ->
           String.replace_prefix(statute, prefix, "") =~ ~r/\A[0-9a-f]+\z/
         end) do
      nil -> rule
      statute -> %{rule | name: statute}
    end
  end

  defp established_identity(_db, _selector, rule, _request_id), do: rule

  defp statute_missing(db, id, statute, request_id, verb) do
    Logger.error(
      "filing remedy kept: statute #{statute} is not installed for verb #{verb}; " <>
        "request=#{request_id}"
    )

    SchedulerMisses.record(
      :recognition,
      "filing-remedy kept: statute=#{statute} verb=#{verb} request=#{request_id}"
    )

    # A refused event never spends an attempt: the remedy stays kept and the
    # next hourly check writes the event again. The refusal itself is logged.
    try do
      EventLog.lifecycle(
        db,
        "filing_remedy_statute_missing",
        statute,
        JSON.encode!(%{request_id: request_id, verb: verb})
      )
    rescue
      error ->
        Logger.error(
          "filing remedy missing-statute event not recorded; row=#{id} #{safe_reason(error)}"
        )
    end

    {:defer_until, now() + @missing_statute_recheck_ms}
  end

  # The class of a failure and a message safe to log: SQLite's fixed phrase for
  # the refusal when there is one, never the message itself.
  @sqlite_phrases [
    {"constraint failed", "constraint"},
    {"database is locked", "database-locked"},
    {"database is busy", "database-busy"},
    {"disk I/O error", "disk-io"},
    {"database or disk is full", "disk-full"},
    {"no such table", "no-such-table"},
    {"readonly database", "read-only"}
  ]

  defp safe_reason(%{__struct__: module} = error) do
    message = if is_exception(error), do: Exception.message(error), else: ""

    phrase =
      Enum.find_value(@sqlite_phrases, "unrecognised", fn {text, code} ->
        if String.contains?(message, text), do: code
      end)

    "class=#{inspect(module)} message=#{phrase}"
  end

  # A readable name for the selector, for logs and lifecycle events.
  defp statute_label(%{"source" => "saved", "role" => role, "name" => name}),
    do: "saved:#{role}/#{name}"

  defp statute_label(%{"source" => "identity", "owner" => "substrate", "name" => name}),
    do: name

  defp statute_label(%{"source" => "identity", "owner" => owner, "name" => name}),
    do: "#{owner}/#{name}"

  defp statute_label(selector), do: inspect(selector)

  # Carry one owed remedy out against its compiled statute, as the closure in
  # `Tightbeam.FilingRemedy` does.
  defp resume(db, rule, request_id, call) do
    case episode(db, rule.name, request_id) do
      %{status: status, producer_key: key}
      when status in ["live", "closed"] and is_binary(key) ->
        :ok

      %{status: status} when status in ["live", "closed"] ->
        raise "filing remedy #{rule.name} has a settled episode without producer identity"

      %{status: status, opened_at: opened_at}
      when status in ["claimed", "dispatched"] ->
        if opened_at + @lease_ms >= now(),
          do: {:defer_until, opened_at + @lease_ms + 1},
          else: dispatch(db, rule, request_id, call)

      _ ->
        dispatch(db, rule, request_id, call)
    end
  rescue
    error in Wakes.RuleEvaluationUnavailable ->
      reraise error, __STACKTRACE__

    error ->
      detail =
        JSON.encode!(%{
          request_id: request_id,
          cause: get_in(call, [:transition, :cause]),
          creator: get_in(call, [:transition, :principal]),
          error: inspect(error.__struct__),
          message: String.slice(Exception.message(error), 0, 256)
        })

      # The original failure is re-raised as it was; a failure to record it is
      # logged on its own rather than dropped.
      try do
        EventLog.lifecycle(db, "filing_remedy_failed", rule.name, detail)
      rescue
        lifecycle_error ->
          Logger.error(
            "filing remedy failure event not recorded; request=#{request_id} " <>
              safe_reason(lifecycle_error)
          )
      end

      reraise error, __STACKTRACE__
  end

  defp dispatch(db, rule, request_id, call) do
    result = RailRemedy.fire(db, handlers(db), rule, request_id, call)

    case result do
      %{pending_decision_id: id} when is_binary(id) ->
        {:await_fact, "escalation-ruled", id}

      _ ->
        case episode(db, rule.name, request_id) do
          %{status: status, producer_key: key}
          when status in ["live", "closed"] and is_binary(key) ->
            :ok

          %{status: status} when status in ["live", "closed"] ->
            raise "filing remedy #{rule.name} has a settled episode without producer identity"

          %{status: status, opened_at: opened_at}
          when status in ["claimed", "dispatched"] ->
            {:defer_until, opened_at + @lease_ms + 1}

          _ ->
            raise "filing remedy #{rule.name} for #{request_id} failed: #{result.outcome}"
        end
    end
  end

  defp episode(db, statute, subject) do
    case DB.query(
           db,
           "SELECT status,producerKey,openedAt FROM rail_remedy_episodes WHERE statute=?1 AND subject=?2",
           [statute, subject]
         ) do
      {:ok, [[status, producer_key, opened_at]]} ->
        %{status: status, producer_key: producer_key, opened_at: opened_at}

      {:ok, []} ->
        nil

      {:error, error} ->
        raise error
    end
  end

  defp statute_digest(rule) do
    rule
    |> Map.take(@operative_fields)
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp encode_principal({tag, value})
       when tag in [:session, :user, :process] and (is_binary(value) or is_nil(value)),
       do: %{Atom.to_string(tag) => value}

  defp encode_principal({:remedy, value}) when is_map(value),
    do: %{"remedy" => TransitionCodec.encode_map!(value)}

  defp encode_principal(other),
    do: raise(ArgumentError, "filing remedy principal is not plain data: #{inspect(other)}")

  defp decode_principal(%{"session" => key}), do: {:session, key}
  defp decode_principal(%{"user" => id}), do: {:user, id}
  defp decode_principal(%{"process" => name}), do: {:process, name}

  defp decode_principal(%{"remedy" => value}) when is_map(value),
    do: {:remedy, TransitionCodec.decode_map!(value)}

  defp decode_principal(other),
    do: raise(ArgumentError, "unknown filing remedy principal: #{inspect(other)}")

  defp decode_call(%{
         "verb" => verb,
         "origin" => origin,
         "principal" => principal,
         "params" => params,
         "predicateOwnerUserId" => owner,
         "transition" => transition
       })
       when is_binary(verb) and is_map(params) and is_map(transition) do
    %{
      verb: verb,
      edge: :row_commit,
      origin: origin,
      principal: decode_principal(principal),
      params: TransitionCodec.decode_map!(params),
      predicate_owner_user_id: owner,
      transition: TransitionCodec.decode_map!(transition)
    }
  end

  defp occurrence_id(statute, request_id) do
    "filing-remedy:" <>
      Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary({statute, request_id})),
        case: :lower
      )
  end

  # Gateway handlers installed by `Tightbeam.FilingRemedy.install_handlers/2`.
  defp handlers(db),
    do: :persistent_term.get({Tightbeam.FilingRemedy, GenServer.whereis(db)}, nil)

  defp now, do: System.system_time(:millisecond)
end
