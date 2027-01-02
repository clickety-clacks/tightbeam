defmodule Tightbeam.SentinelEvidence do
  @moduledoc """
  Typed observations that a supervised sentinel read from an external API.

  An event declares `witness = "<type>/v1"` in its bundle manifest and then has
  exactly two details: `scope`, the canonical selection, and `witness`, one
  compact JSON observation. When such a post is bound to its launch
  (`Tightbeam.SentinelLaunches`), the gateway validates the observation against
  its type and indexes it in `sentinel_observations` in the same transaction as
  the condition fact. Matching then reads typed fields from that index, never
  the payload text. A post of a witness event that is not launch-bound files as
  an ordinary fact and is never indexed.

  Every observation has this shape:

      {"v": 1, "type": "<type>/v1", "subject": {...}, "occurrence": "<id>",
       "observedAt": <ms>, "providerAt": <ms> | null,
       "order": {"basis": "provider" | "serialized", "value": <integer>},
       "result": {...}, "corrects": null | "<occurrence>"}

  `scope` must equal the canonical selection of `subject`: its compact JSON
  with sorted keys. The selection is the event (which names the watcher) plus
  that scope. An occurrence is unique within its selection. A retry of the same
  occurrence with identical content returns the original fact, even from a later
  launch. Only `observedAt` may differ: a later read of the same occurrence
  returns the original fact, which keeps the time it was first read. A retry
  with any other difference is a conflict. A launch-bound post whose observation
  is malformed is refused and files nothing.

  | type | mode | subject | order | result |
  | --- | --- | --- | --- | --- |
  | `github.pull.head/v1` | current | repo, pull | serialized sample | state, head, base; or unavailable with reason |
  | `github.pull.merge/v1` | occurrence | repo, pull | provider | mergeCommit, base, observedHead or null, mergedAt |
  | `github.check.attempt/v1` | occurrence | repo, commit, app, job | provider run | attempt or null, suite or null, status, conclusion |
  | `route.build/v1` | current | route | serialized sample | serving with build, or unavailable with reason |

  A check run is its own occurrence, identified and ordered by its GitHub run
  ID. `suite` is the GitHub check suite that ran it, or null when GitHub did
  not say. Runs in different suites are not reruns of one another, so order
  runs only within one suite; when the suite is null, which run is a rerun of
  which is unknown. A check correction may name only a run in its own proven
  suite.

  A current sample is ordered by the gateway's launch sequence, never by a
  clock, then by its serialized value within that launch.
  A sample at or behind the newest one already admitted for the same selection
  is kept as delayed history and never becomes current. A correction names an
  earlier occurrence of the same selection and withdraws it.
  """

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn
  alias Tightbeam.SentinelLaunches

  @oid ~r/\A[0-9a-f]{40}\z/
  @repo ~r/\Agithub\.com\/[A-Za-z0-9][A-Za-z0-9._-]*\/[A-Za-z0-9._-]+\z/
  @ref ~r/\Arefs\/heads\/\S+\z/

  @types %{
    "github.pull.head/v1" => %{mode: "current", basis: "serialized"},
    "github.pull.merge/v1" => %{mode: "occurrence", basis: "provider"},
    "github.check.attempt/v1" => %{mode: "occurrence", basis: "provider"},
    "route.build/v1" => %{mode: "current", basis: "serialized"}
  }

  @ddl """
  CREATE TABLE IF NOT EXISTS sentinel_observations (
    factId          INTEGER PRIMARY KEY REFERENCES condition_facts(id) ON DELETE CASCADE,
    launchId        TEXT NOT NULL REFERENCES sentinel_launches(launchId),
    launchSeq       INTEGER NOT NULL,
    event           TEXT NOT NULL,
    selection       TEXT NOT NULL,
    witness         TEXT NOT NULL,
    mode            TEXT NOT NULL CHECK (mode IN ('current', 'occurrence')),
    occurrence      TEXT NOT NULL,
    observedAt      INTEGER NOT NULL,
    providerAt      INTEGER,
    orderBasis      TEXT NOT NULL CHECK (orderBasis IN ('provider', 'serialized')),
    orderValue      INTEGER NOT NULL,
    corrects        TEXT,
    delayed         INTEGER NOT NULL CHECK (delayed IN (0, 1)),
    observation     TEXT NOT NULL,
    UNIQUE (event, selection, occurrence)
  );
  CREATE INDEX IF NOT EXISTS sentinel_observations_order
    ON sentinel_observations (event, selection, delayed, launchSeq, orderValue, factId);
  """

  @doc "The witness types an event may declare."
  @spec witness_types() :: [String.t()]
  def witness_types, do: @types |> Map.keys() |> Enum.sort()

  @doc false
  # Called from `SentinelLaunches.ensure_schema/1`, inside its transaction.
  def ensure_schema_in_txn(%Txn{} = txn), do: Txn.exec(txn, @ddl)

  @doc "The canonical scope for a subject: compact JSON with sorted keys."
  @spec selection(map()) :: String.t()
  def selection(subject) when is_map(subject), do: canonical(subject)

  @doc """
  Validate a launch-bound witness post before its fact is written. Returns
  `{:ok, observation}`, `{:replay, fact_id}` for an identical retry of a
  recorded occurrence, or `{:error, denial}`.
  """
  @spec prepare_in_txn(Txn.t(), map(), map()) ::
          {:ok, map()} | {:replay, pos_integer()} | {:error, map()}
  def prepare_in_txn(%Txn{} = txn, %{qualified: event, witness: type}, details) do
    with {:ok, decoded} <- decode(details["witness"]),
         :ok <- valid(type, decoded),
         :ok <- same_scope(details["scope"], decoded["subject"]) do
      observation = Map.put(decoded, "event", event)

      case recorded(txn, event, details["scope"], decoded["occurrence"]) do
        nil ->
          with :ok <- correction_target(txn, event, details["scope"], decoded) do
            {:ok, observation}
          end

        {fact_id, stored} ->
          if immutable(JSON.decode!(stored)) == immutable(decoded),
            do: {:replay, fact_id},
            else: denial("conflict", "occurrence already has different immutable content")
      end
    end
  end

  @doc "Index a validated observation for a fact just written and bound to `launch_id`."
  @spec record_in_txn(Txn.t(), pos_integer(), String.t(), map()) :: map()
  def record_in_txn(%Txn{} = txn, fact_id, launch_id, observation) do
    launch = SentinelLaunches.get(txn, launch_id)
    %{mode: mode} = Map.fetch!(@types, observation["type"])
    event = observation["event"]
    selection = selection(observation["subject"])
    order = observation["order"]

    delayed =
      mode == "current" and
        Txn.q(
          txn,
          """
          SELECT 1 FROM sentinel_observations
          WHERE event = ?1 AND selection = ?2 AND delayed = 0
            AND (launchSeq > ?3 OR (launchSeq = ?3 AND orderValue >= ?4))
          LIMIT 1
          """,
          [event, selection, launch.seq, order["value"]]
        ) != []

    Txn.q(
      txn,
      """
      INSERT INTO sentinel_observations
        (factId, launchId, launchSeq, event, selection, witness, mode, occurrence,
         observedAt, providerAt, orderBasis, orderValue, corrects, delayed, observation)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)
      """,
      [
        fact_id,
        launch_id,
        launch.seq,
        event,
        selection,
        observation["type"],
        mode,
        observation["occurrence"],
        observation["observedAt"],
        observation["providerAt"],
        order["basis"],
        order["value"],
        observation["corrects"],
        if(delayed, do: 1, else: 0),
        canonical(Map.delete(observation, "event"))
      ]
    )

    get!(txn, fact_id)
  end

  @doc """
  What the selection's current-state observations say now.

  `{:ok, obs, coverage}`: the newest ordered sample answers, and its launch is
  still running. `{:unknown, reason, last}`: the newest sample cannot answer.
  The reason is `"route-unavailable"` (the watcher could not read the route),
  `"read-unavailable"` (the watcher could not read the pull request head),
  `"coverage-lapsed"` (the launch that took it has ended or was replaced, and
  the current launch has not yet read it, including after a gateway restart),
  `"withdrawn"` (a correction withdrew it) or `"conflicting"` (two launches that
  are both still open sampled it, so neither can be ordered first). `last` is the newest
  sample that did answer, or nil. `:awaiting`: no launch-bound sample exists.
  Delayed samples never answer.
  """
  @spec current(Txn.t() | DB.server(), %{event: String.t(), scope: String.t()}) ::
          {:ok, map(), map()} | {:unknown, String.t(), map() | nil} | :awaiting
  def current(source, selection), do: elem(current_with_sample(source, selection), 0)

  # Keep the ordered sample for history even when the reading failed.
  # Only the answer determines whether it can supply a current value.
  @doc false
  def current_with_sample(source, %{event: event, scope: scope}) do
    params = [event, scope]

    # Each question reads the whole selection, so no window of recent samples
    # can hide a rival launch or the last sample that answered.
    newest =
      first(
        source,
        select() <>
          """
          WHERE o.event = ?1 AND o.selection = ?2 AND o.mode = 'current' AND o.delayed = 0
          ORDER BY o.launchSeq DESC, o.orderValue DESC, o.factId DESC
          LIMIT 1
          """,
        params
      )

    {answer(source, params, newest), newest}
  end

  defp answer(source, params, newest) do
    cond do
      is_nil(newest) ->
        :awaiting

      # Delayed samples count: an older launch still sampling is still a rival.
      open_launches(source, params) > 1 ->
        {:unknown, "conflicting", nil}

      newest.corrected_by ->
        {:unknown, "withdrawn", last_answer(source, params)}

      unavailable?(newest) ->
        {:unknown, unavailable_reason(newest.witness), last_answer(source, params)}

      is_integer(newest.origin.ended_at) ->
        {:unknown, "coverage-lapsed", newest}

      true ->
        {:ok, newest, %{coverage: "live", last_reading_at: newest.observed_at}}
    end
  end

  defp open_launches(source, params) do
    [[count]] =
      rows(
        source,
        """
        SELECT COUNT(DISTINCT o.launchId)
        FROM sentinel_observations o JOIN sentinel_launches l ON l.launchId = o.launchId
        WHERE o.event = ?1 AND o.selection = ?2 AND o.mode = 'current' AND l.endedAt IS NULL
        """,
        params
      )

    count
  end

  # The newest ordered sample that answered: neither unavailable nor withdrawn.
  defp last_answer(source, params) do
    first(
      source,
      select() <>
        """
        WHERE o.event = ?1 AND o.selection = ?2 AND o.mode = 'current' AND o.delayed = 0
          AND json_extract(o.observation, '$.result.state') IS NOT 'unavailable'
          AND NOT EXISTS (
            SELECT 1 FROM sentinel_observations c
            WHERE c.event = o.event AND c.selection = o.selection AND c.corrects = o.occurrence
          )
        ORDER BY o.launchSeq DESC, o.orderValue DESC, o.factId DESC
        LIMIT 1
        """,
      params
    )
  end

  defp first(source, sql, params) do
    case rows(source, sql, params) do
      [row] -> observation(source, row)
      [] -> nil
    end
  end

  @doc "One recorded occurrence of a selection, with its original time, or nil."
  @spec occurrence(Txn.t() | DB.server(), map(), String.t()) :: map() | nil
  def occurrence(source, %{event: event, scope: scope}, occurrence) when is_binary(occurrence) do
    case rows(
           source,
           select() <> "WHERE o.event = ?1 AND o.selection = ?2 AND o.occurrence = ?3",
           [event, scope, occurrence]
         ) do
      [row] -> observation(source, row)
      [] -> nil
    end
  end

  @doc """
  Every recorded observation of a selection, newest committed first. Pass the
  last `fact_id` seen as `before` for the next page.
  """
  @spec observations(Txn.t() | DB.server(), map(), keyword()) :: [map()]
  def observations(source, %{event: event, scope: scope}, opts \\ []) do
    before = Keyword.get(opts, :before)
    limit = Keyword.get(opts, :limit, 50)

    rows(
      source,
      select() <>
        """
        WHERE o.event = ?1 AND o.selection = ?2 AND (?3 IS NULL OR o.factId < ?3)
        ORDER BY o.factId DESC LIMIT ?4
        """,
      [event, scope, before, limit]
    )
    |> Enum.map(&observation(source, &1))
  end

  @doc "The indexed observation of a fact, or nil."
  @spec get(Txn.t() | DB.server(), pos_integer()) :: map() | nil
  def get(source, fact_id) do
    case rows(source, select() <> "WHERE o.factId = ?1", [fact_id]) do
      [row] -> observation(source, row)
      [] -> nil
    end
  end

  defp get!(source, fact_id), do: get(source, fact_id) || raise("observation #{fact_id} missing")

  defp select do
    """
    SELECT o.factId, o.event, o.selection, o.witness, o.mode, o.occurrence, o.observedAt,
           o.providerAt, o.orderBasis, o.orderValue, o.corrects, o.delayed, o.observation,
           c.ts, o.launchId
    FROM sentinel_observations o JOIN condition_facts c ON c.id = o.factId
    """
  end

  defp observation(source, [
         fact_id,
         event,
         selection,
         witness,
         mode,
         occurrence,
         observed_at,
         provider_at,
         basis,
         value,
         corrects,
         delayed,
         encoded,
         recorded_at,
         launch_id
       ]) do
    decoded = JSON.decode!(encoded)

    corrected_by =
      case rows(
             source,
             "SELECT occurrence FROM sentinel_observations WHERE event = ?1 AND selection = ?2 AND corrects = ?3 ORDER BY factId LIMIT 1",
             [event, selection, occurrence]
           ) do
        [[by]] -> by
        [] -> nil
      end

    %{
      fact_id: fact_id,
      watcher: event |> String.split("/") |> Enum.take(2) |> Enum.join("/"),
      selection: %{event: event, scope: selection},
      witness: witness,
      mode: mode,
      occurrence: occurrence,
      subject: decoded["subject"],
      result: decoded["result"],
      observed_at: observed_at,
      provider_at: provider_at,
      recorded_at: recorded_at,
      order: %{basis: basis, value: value},
      delayed: delayed == 1,
      corrects: corrects,
      corrected_by: corrected_by,
      origin: SentinelLaunches.get(source, launch_id)
    }
  end

  defp unavailable?(obs), do: obs.result["state"] == "unavailable"

  defp unavailable_reason("route.build/v1"), do: "route-unavailable"
  defp unavailable_reason(_witness), do: "read-unavailable"

  defp recorded(txn, event, scope, occurrence) do
    case Txn.q(
           txn,
           "SELECT factId, observation FROM sentinel_observations WHERE event = ?1 AND selection = ?2 AND occurrence = ?3",
           [event, scope, occurrence]
         ) do
      [[fact_id, stored]] -> {fact_id, stored}
      [] -> nil
    end
  end

  defp correction_target(_txn, _event, _scope, %{"corrects" => nil}), do: :ok

  defp correction_target(txn, event, scope, %{"corrects" => target} = observation) do
    case recorded(txn, event, scope, target) do
      nil ->
        denial("invalid", "correction must name a recorded occurrence of the same selection")

      {_fact_id, stored} ->
        if same_suite?(observation, JSON.decode!(stored)),
          do: :ok,
          else: denial("invalid", "a check correction must name a run in the same proven suite")
    end
  end

  # Runs in different suites, or with no suite GitHub named, are unrelated: a
  # check correction may withdraw only a run in its own proven suite.
  defp same_suite?(
         %{"type" => "github.check.attempt/v1", "result" => %{"suite" => suite}},
         %{"result" => %{"suite" => suite}}
       )
       when is_integer(suite),
       do: true

  defp same_suite?(%{"type" => "github.check.attempt/v1"}, _stored), do: false
  defp same_suite?(_observation, _stored), do: true

  defp decode(text) when is_binary(text) do
    case JSON.decode(text) do
      {:ok, %{} = value} -> {:ok, value}
      _ -> denial("invalid", "witness detail must be one JSON object")
    end
  end

  defp decode(_text), do: denial("invalid", "witness detail must be one JSON object")

  defp same_scope(scope, subject) when is_map(subject) do
    if scope == canonical(subject),
      do: :ok,
      else: denial("invalid", "scope must be the canonical JSON of the witness subject")
  end

  defp same_scope(_scope, _subject), do: denial("invalid", "witness subject must be an object")

  defp valid(type, value) do
    %{basis: basis} = Map.fetch!(@types, type)

    common =
      Enum.sort(Map.keys(value)) ==
        ~w(corrects observedAt occurrence order providerAt result subject type v) and
        value["v"] == 1 and value["type"] == type and
        nonempty?(value["occurrence"]) and timestamp?(value["observedAt"]) and
        (is_nil(value["providerAt"]) or timestamp?(value["providerAt"])) and
        value["order"] |> is_map() and
        Enum.sort(Map.keys(value["order"])) == ["basis", "value"] and
        value["order"]["basis"] == basis and is_integer(value["order"]["value"]) and
        value["order"]["value"] >= 0 and
        (is_nil(value["corrects"]) or
           (nonempty?(value["corrects"]) and value["corrects"] != value["occurrence"]))

    if common and typed?(type, value["subject"], value["result"]),
      do: :ok,
      else: denial("invalid", "witness observation does not match #{type}")
  end

  defp typed?("github.pull.head/v1", subject, result) do
    pull?(subject) and
      case result do
        %{"state" => "unavailable", "reason" => reason} ->
          keys?(result, ~w(reason state)) and nonempty?(reason)

        _ ->
          keys?(result, ~w(base head state)) and result["state"] in ~w(open closed merged) and
            oid?(result["head"]) and ref?(result["base"])
      end
  end

  defp typed?("github.pull.merge/v1", subject, result) do
    pull?(subject) and keys?(result, ~w(base mergeCommit mergedAt observedHead)) and
      oid?(result["mergeCommit"]) and ref?(result["base"]) and timestamp?(result["mergedAt"]) and
      (is_nil(result["observedHead"]) or oid?(result["observedHead"]))
  end

  defp typed?("github.check.attempt/v1", subject, result) do
    keys?(subject, ~w(app commit job repo)) and repo?(subject["repo"]) and
      oid?(subject["commit"]) and nonempty?(subject["app"]) and nonempty?(subject["job"]) and
      keys?(result, ~w(attempt conclusion status suite)) and
      (is_nil(result["attempt"]) or (is_integer(result["attempt"]) and result["attempt"] >= 1)) and
      (is_nil(result["suite"]) or (is_integer(result["suite"]) and result["suite"] >= 1)) and
      result["status"] in ~w(queued in_progress completed) and
      ((result["status"] == "completed" and nonempty?(result["conclusion"])) or
         (result["status"] != "completed" and is_nil(result["conclusion"])))
  end

  defp typed?("route.build/v1", subject, result) do
    keys?(subject, ~w(route)) and nonempty?(subject["route"]) and
      case result do
        %{"state" => "serving", "build" => build} ->
          keys?(result, ~w(build state)) and keys?(build, ~w(product sourceCommit tag)) and
            nonempty?(build["product"]) and nonempty?(build["tag"]) and
            oid?(build["sourceCommit"])

        %{"state" => "unavailable", "reason" => reason} ->
          keys?(result, ~w(reason state)) and nonempty?(reason)

        _ ->
          false
      end
  end

  @doc false
  def pull?(subject) do
    keys?(subject, ~w(pull repo)) and repo?(subject["repo"]) and is_integer(subject["pull"]) and
      subject["pull"] > 0
  end

  defp keys?(value, keys), do: is_map(value) and Enum.sort(Map.keys(value)) == keys
  defp repo?(value), do: is_binary(value) and Regex.match?(@repo, value)
  defp oid?(value), do: is_binary(value) and Regex.match?(@oid, value)
  defp ref?(value), do: is_binary(value) and Regex.match?(@ref, value)
  defp nonempty?(value), do: is_binary(value) and value != "" and byte_size(value) <= 512
  defp timestamp?(value), do: is_integer(value) and value > 0

  # Compact JSON with object keys in sorted order, so equal content has equal
  # text. Sentinels produce the same bytes with Python's
  # json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).
  defp canonical(map) when is_map(map) do
    pairs =
      map
      |> Enum.sort_by(fn {key, _value} -> key end)
      |> Enum.map_join(",", fn {key, value} -> JSON.encode!(key) <> ":" <> canonical(value) end)

    "{" <> pairs <> "}"
  end

  defp canonical(list) when is_list(list),
    do: "[" <> Enum.map_join(list, ",", &canonical/1) <> "]"

  defp canonical(value), do: JSON.encode!(value)

  # A later read of the same occurrence carries a later `observedAt`; the
  # occurrence itself is unchanged, so the read time is not compared.
  defp immutable(observation), do: observation |> Map.delete("observedAt") |> canonical()

  defp rows(%Txn{} = txn, sql, params), do: Txn.q(txn, sql, params)

  defp rows(db, sql, params) do
    {:ok, rows} = DB.query(db, sql, params)
    rows
  end

  defp denial(code, message), do: {:error, %{code: code, message: message}}
end
