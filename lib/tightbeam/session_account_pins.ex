defmodule Tightbeam.SessionAccountPins do
  @moduledoc """
  A session pinned to one provider account.

  A pinned session's turns run on its pinned account instead of the account
  serving its harness on its host. Automatic switching never moves a pinned
  session to another account; changing the pin is how a caller moves it. The pin
  applies while the session runs on the account's harness and host and the
  account has not been removed; otherwise the session follows the serving
  account, as an unpinned session does.

  The turn reaches the account through the harness adapter keyed by the
  account's slot, `{harness, slot, host}`, so any harness whose adapter offers
  provider accounts is covered without harness-specific code here.
  """

  # The `session_account_pins` table is created by `Tightbeam.Schema`.

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  @doc """
  SQL for the account a session's pin selects, or NULL. `alias` names a
  `sessions` row in the enclosing query.
  """
  def pinned_sql(alias) do
    """
    (SELECT pin.accountId FROM session_account_pins pin
     JOIN provider_accounts pinned ON pinned.id=pin.accountId
       AND pinned.harness=#{alias}.harness AND pinned.host=#{alias}.host
       AND pinned.loginState!='removed'
     WHERE pin.sessionKey=#{alias}.sessionKey)
    """
  end

  @doc """
  SQL for the account a session's turns run on: its pin, else `serving_column`.
  """
  def effective_sql(alias, serving_column),
    do: "COALESCE(#{pinned_sql(alias)}, #{serving_column})"

  @doc """
  Pin `session_key` to `account_id`, or clear its pin with `nil`. The account
  must belong to the session's harness and host.
  """
  def pin(db, session_key, account_id, pinned_by \\ nil) do
    case DB.transaction(db, &pin_in_txn(&1, session_key, account_id, pinned_by)) do
      {:ok, result} -> result
      {:error, _} = error -> error
    end
  end

  @doc false
  def pin_in_txn(txn, session_key, account_id, pinned_by \\ nil)

  def pin_in_txn(txn, session_key, nil, _pinned_by) do
    case Txn.q(txn, "SELECT harness, host FROM sessions WHERE sessionKey=?1", [session_key]) do
      [[harness, host]] ->
        Txn.q(txn, "DELETE FROM session_account_pins WHERE sessionKey=?1", [session_key])
        if Txn.changes(txn) == 1, do: released_in_txn(txn, session_key, harness, host)
        {:ok, account_in_txn(txn, session_key)}

      [] ->
        {:error, :unknown_session}
    end
  end

  def pin_in_txn(txn, session_key, account_id, pinned_by) do
    case Txn.q(
           txn,
           """
           SELECT s.harness, s.host, a.harness, a.host
           FROM sessions s
           LEFT JOIN provider_accounts a ON a.id=?2 AND a.loginState!='removed'
           WHERE s.sessionKey=?1
           """,
           [session_key, account_id]
         ) do
      [] ->
        {:error, :unknown_session}

      [[_, _, nil, nil]] ->
        {:error, :unknown_account}

      [[harness, host, harness, host]] ->
        Txn.q(
          txn,
          """
          INSERT INTO session_account_pins (sessionKey, accountId, pinnedAt, pinnedBy)
          VALUES (?1, ?2, ?3, ?4)
          ON CONFLICT(sessionKey) DO UPDATE SET
            accountId=excluded.accountId, pinnedAt=excluded.pinnedAt, pinnedBy=excluded.pinnedBy
          WHERE session_account_pins.accountId!=excluded.accountId
          """,
          [session_key, account_id, System.system_time(:millisecond), pinned_by]
        )

        if Txn.changes(txn) == 1, do: released_in_txn(txn, session_key, harness, host)
        {:ok, account_in_txn(txn, session_key)}

      [[harness, host, account_harness, account_host]] ->
        {:error, {:account_route_mismatch, %{harness: harness, host: host}, %{harness: account_harness, host: account_host}}}
    end
  end

  # A new pin is a new account for this session: messages held because the
  # previous account refused their model or ran out are released to it, as a
  # serving change releases them for unpinned sessions. The caller refreshes
  # coordinator hold decisions.
  defp released_in_txn(txn, session_key, harness, host) do
    if account_schema_in_txn?(txn) do
      _ = Tightbeam.Wakes.redeliver_account_model_holds_in_txn(txn, harness, host)

      Txn.q(
        txn,
        """
        SELECT DISTINCT source.sourceTurnSeq FROM health_redelivery_attempts source
        JOIN account_turn_limit_attempts attempt ON attempt.failedTurnSeq=source.sourceTurnSeq
        WHERE source.sessionKey=?1 AND source.redeliveryTurnSeq IS NULL
        ORDER BY source.sourceTurnSeq
        """,
        [session_key]
      )
      |> Enum.each(fn [seq] -> Tightbeam.Wakes.redeliver_account_switch_in_txn(txn, seq) end)
    end

    :ok
  end

  defp account_schema_in_txn?(txn) do
    Txn.q(
      txn,
      "SELECT COUNT(*) FROM sqlite_schema WHERE type='table' AND name IN ('account_turn_limit_attempts','harness_model_rate_limit_accounts')"
    ) == [[2]]
  end

  @doc """
  The account `session_key`'s pin selects, or nil when it has no pin in effect.
  """
  def pinned_account_in_txn(txn, session_key) do
    case Txn.q(txn, "SELECT #{pinned_sql("s")} FROM sessions s WHERE s.sessionKey=?1", [session_key]) do
      [[account_id]] -> account_id
      [] -> nil
    end
  end

  @doc false
  def account_in_txn(txn, session_key) do
    txn
    |> Txn.q(accounts_sql("= ?1"), [session_key])
    |> Enum.map(&row/1)
    |> case do
      [{_key, account}] -> account
      [] -> nil
    end
  end

  @doc """
  The route a session's turns take on `harness`: its pin there, else the
  account serving `harness` on `host`. The session may still be on another
  harness. `%{}` when no usable account is selected, as for a route without
  provider accounts.
  """
  def route(db, session_key, harness, host) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT account.id, account.slot FROM provider_accounts account
        WHERE account.loginState='signed_in' AND account.enabled=1 AND account.id=COALESCE(
          (SELECT pin.accountId FROM session_account_pins pin
           JOIN provider_accounts pinned ON pinned.id=pin.accountId
             AND pinned.harness=?2 AND pinned.host=?3 AND pinned.loginState!='removed'
           WHERE pin.sessionKey=?1),
          (SELECT accountId FROM account_serving WHERE harness=?2 AND host=?3))
        """,
        [session_key, harness, host]
      )

    case rows do
      [[account_id, slot]] -> %{account_id: account_id, account_slot: slot}
      [] -> %{}
    end
  end

  @doc """
  The account each session runs on, keyed by session key: `%{id, label,
  pinned}` where `pinned` says whether a pin chose it. Sessions on a route with
  no provider account are absent. Empty when provider accounts are not set up.
  """
  def accounts(db \\ DB, session_keys)

  def accounts(_db, []), do: %{}

  def accounts(db, session_keys) do
    if provider_accounts_schema?(db) do
      placeholders = Enum.map_join(1..length(session_keys), ",", &"?#{&1}")
      {:ok, rows} = DB.query(db, accounts_sql("IN (#{placeholders})"), session_keys)
      Map.new(rows, &row/1)
    else
      %{}
    end
  end

  defp provider_accounts_schema?(db) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT COUNT(*) FROM sqlite_schema WHERE type='table' AND name IN ('provider_accounts','account_serving','session_account_pins')"
      )

    rows == [[3]]
  end

  defp accounts_sql(key_filter) do
    """
    SELECT s.sessionKey, account.id, account.label, #{pinned_sql("s")} IS NOT NULL
    FROM sessions s
    LEFT JOIN account_serving serving ON serving.harness=s.harness AND serving.host=s.host
    JOIN provider_accounts account ON account.id=#{effective_sql("s", "serving.accountId")}
    WHERE s.sessionKey #{key_filter}
    """
  end

  defp row([session_key, id, label, pinned]),
    do: {session_key, %{id: id, label: label, pinned: pinned in [1, true]}}
end
