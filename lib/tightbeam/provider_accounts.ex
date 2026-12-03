defmodule Tightbeam.ProviderAccounts do
  @moduledoc """
  Durable identities for provider logins and the account serving each harness on
  a host. Credential files and their lifecycle belong to Tightbeam.Credentials.
  """

  alias Tightbeam.{DB, Id, Schema}
  alias Tightbeam.DB.Txn

  def enabled?, do: Tightbeam.FeatureFlags.read(:provider_accounts_enabled) == true

  @shape "provider-accounts-v1"
  @account_fields ~w(id host provider harness label kind slot loginState loginReason identityKey identityReason enabled signedInAt updatedAt rowVersion)
  @serving_fields ~w(harness host accountId revision reason sinceAt previousAccountId)
  @limit_fields ~w(id accountId identityKey scope observedAt lastObservedAt resetAt resetSource standingId evidenceKind evidenceTurnSeq clearedAt clearCause)

  @account_select Enum.join(@account_fields, ",")
  @serving_select Enum.join(@serving_fields, ",")
  @limit_select Enum.join(@limit_fields, ",")

  @schema """
  CREATE TABLE provider_accounts (
    id TEXT PRIMARY KEY NOT NULL,
    host TEXT NOT NULL,
    provider TEXT NOT NULL,
    harness TEXT NOT NULL,
    label TEXT NOT NULL CHECK (length(label) BETWEEN 1 AND 80),
    kind TEXT NOT NULL CHECK (kind IN ('subscription', 'api_key')),
    slot TEXT NOT NULL CHECK (slot = 'shared' OR slot = id),
    loginState TEXT NOT NULL CHECK (loginState IN ('signed_in', 'needs_sign_in', 'unknown', 'removed')),
    loginReason TEXT NOT NULL CHECK (loginReason IN ('ok', 'never_verified', 'rejected_by_provider', 'expired_not_refreshed', 'scope_insufficient', 'file_missing', 'unreadable', 'host_unreachable', 'duplicate_account', 'removed_by_operator')),
    identityKey TEXT,
    identityReason TEXT CHECK (identityReason IN ('not_checked', 'file_missing', 'unreadable', 'not_exposed_by_provider', 'host_unreachable')),
    enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
    signedInAt INTEGER,
    updatedAt INTEGER NOT NULL,
    rowVersion INTEGER NOT NULL,
    UNIQUE (host, harness, slot),
    UNIQUE (harness, host, id),
    CHECK (kind != 'api_key' OR slot = 'shared'),
    CHECK ((identityKey IS NULL) = (identityReason IS NOT NULL))
  );

  CREATE UNIQUE INDEX provider_accounts_active_label
  ON provider_accounts (host, harness, label) WHERE loginState != 'removed';

  CREATE TABLE account_serving (
    harness TEXT NOT NULL,
    host TEXT NOT NULL,
    accountId TEXT,
    revision INTEGER NOT NULL CHECK (revision > 0),
    reason TEXT NOT NULL CHECK (reason IN ('initial', 'operator', 'exhausted', 'login_unusable', 'removed', 'recovered_from_none', 'none_signed_in', 'all_removed')),
    sinceAt INTEGER NOT NULL,
    previousAccountId TEXT,
    PRIMARY KEY (harness, host),
    FOREIGN KEY (harness, host, accountId) REFERENCES provider_accounts (harness, host, id),
    FOREIGN KEY (harness, host, previousAccountId) REFERENCES provider_accounts (harness, host, id)
  );

  CREATE TABLE account_limits (
    id TEXT PRIMARY KEY NOT NULL,
    accountId TEXT NOT NULL REFERENCES provider_accounts (id),
    identityKey TEXT,
    scope TEXT NOT NULL CHECK (
      scope IN ('account', 'primary', 'secondary', 'five_hour', 'seven_day')
      OR scope GLOB 'additional:?*' OR scope GLOB 'limit:?*'
    ),
    observedAt INTEGER NOT NULL,
    lastObservedAt INTEGER NOT NULL CHECK (lastObservedAt >= observedAt),
    resetAt INTEGER,
    resetSource TEXT NOT NULL CHECK (resetSource IN ('provider_stated', 'reading', 'assumed', 'none')),
    standingId TEXT NOT NULL,
    evidenceKind TEXT NOT NULL,
    evidenceTurnSeq INTEGER,
    clearedAt INTEGER,
    clearCause TEXT CHECK (clearCause IN ('reset_passed', 'probe_succeeded', 'reading_below_limit', 'turn_succeeded', 'signed_in_again', 'operator', 'assumed_expiry', 'account_removed')),
    CHECK ((resetAt IS NULL) = (resetSource = 'none')),
    CHECK ((clearedAt IS NULL) = (clearCause IS NULL))
  );

  CREATE INDEX account_limits_account ON account_limits (accountId, observedAt, id);
  CREATE INDEX account_limits_active_identity ON account_limits (identityKey, scope)
  WHERE clearedAt IS NULL AND identityKey IS NOT NULL;

  CREATE UNIQUE INDEX account_limits_one_standing
  ON account_limits (accountId, scope) WHERE clearedAt IS NULL;

  CREATE TABLE capacity_windows (
    accountId TEXT NOT NULL REFERENCES provider_accounts (id),
    windowId TEXT NOT NULL,
    windowScope TEXT NOT NULL CHECK (windowScope IN ('account', 'model')),
    model TEXT,
    usedPercent REAL NOT NULL CHECK (usedPercent BETWEEN 0 AND 100),
    resetAt INTEGER,
    windowSeconds INTEGER,
    observedAt INTEGER NOT NULL,
    readAttemptAt INTEGER NOT NULL CHECK (readAttemptAt <= observedAt),
    freshness TEXT NOT NULL,
    PRIMARY KEY (accountId, windowId),
    CHECK (windowScope = 'model' OR model IS NULL)
  );

  ALTER TABLE turns ADD COLUMN accountId TEXT REFERENCES provider_accounts (id);
  """

  @doc false
  def ensure_schema(db) do
    case DB.transaction(db, fn txn ->
           :ok =
             Txn.exec(txn, """
             CREATE TABLE IF NOT EXISTS provider_account_schema_stamp (
               id INTEGER PRIMARY KEY CHECK (id = 0),
               shape TEXT NOT NULL
             )
             """)

           case schema_stamp_status!(
                  Txn.q(txn, "SELECT shape FROM provider_account_schema_stamp")
                ) do
             :missing ->
               :ok = Txn.exec(txn, @schema)
               Txn.q(txn, "INSERT INTO provider_account_schema_stamp VALUES (0, ?1)", [@shape])

             :current ->
               :ok
           end

           schema_checkpoint()
           :ok
         end) do
      {:ok, :ok} ->
        :ok

      {:error, %Schema.ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise Schema.ShapeError, message: "provider account migration failed: #{inspect(error)}"
    end
  end

  @doc false
  def schema_stamp_status!([]), do: :missing
  def schema_stamp_status!([[@shape]]), do: :current

  def schema_stamp_status!(rows) do
    raise Schema.ShapeError,
      message: "incompatible provider account schema stamp: #{inspect(rows)}"
  end

  @doc false
  def switching_setting_key(harness), do: "account-switching:#{harness}"

  @doc "List provider accounts, including removed accounts kept for attribution."
  def list(db \\ DB) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT #{@account_select} FROM provider_accounts ORDER BY host, harness, label, id"
      )

    Enum.map(rows, &account_row/1)
  end

  @doc "Read one account by its stable ID."
  def get(db \\ DB, id) do
    {:ok, rows} =
      DB.query(db, "SELECT #{@account_select} FROM provider_accounts WHERE id = ?1", [id])

    one(rows, &account_row/1)
  end

  @doc false
  def ensure_home_schema(db) do
    DB.execute(db, """
    CREATE TABLE IF NOT EXISTS account_home_epochs (
      accountId TEXT PRIMARY KEY NOT NULL REFERENCES provider_accounts (id) ON DELETE CASCADE,
      epoch TEXT NOT NULL,
      path TEXT NOT NULL
    )
    """)
  end

  @doc false
  def assert_home_opt_out_safe!(db) do
    {:ok, schema} =
      DB.query(db, "SELECT 1 FROM sqlite_schema WHERE name='account_home_epochs'")

    if schema != [] do
      {:ok, active} =
        DB.query(db, """
        SELECT 1 FROM account_home_epochs AS home
        JOIN provider_accounts AS account ON account.id = home.accountId
        WHERE account.loginState != 'removed'
        LIMIT 1
        """)

      if active != [] do
        raise Schema.ShapeError,
          message: "cannot disable provider accounts while a managed Claude home is committed"
      end
    end

    :ok
  end

  @doc false
  def committed_claude_home(db, host, slot) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT home.epoch, home.path FROM account_home_epochs AS home
        JOIN provider_accounts AS account ON account.id = home.accountId
        WHERE account.host = ?1 AND account.harness = 'claude' AND account.slot = ?2
          AND account.loginState != 'removed'
        """,
        [host, slot]
      )

    one(rows, fn [epoch, path] -> %{epoch: epoch, path: path} end)
  end

  @doc false
  def publish_claude_home(db, host, slot, %{epoch: epoch, path: path}, registration) do
    alias Tightbeam.AccountWriter

    {base_dir, ssh} = registration || {nil, nil}
    now = System.system_time(:millisecond)

    DB.transaction(db, fn txn ->
      with :ok <- AccountWriter.idle_in_txn(txn, "claude:#{slot}@#{host}") do
        rows =
          Txn.q(
            txn,
            """
            UPDATE provider_accounts SET
              kind='subscription', loginState='signed_in', loginReason='ok',
              identityReason=CASE WHEN identityKey IS NULL THEN 'not_exposed_by_provider' END,
              signedInAt=MAX(COALESCE(signedInAt, 0)+1, ?3),
              updatedAt=?3, rowVersion=MAX(rowVersion+1, ?3)
            WHERE host=?1 AND harness='claude' AND slot=?2 AND loginState!='removed'
              AND (?4 IS NULL OR EXISTS (
                SELECT 1 FROM hosts WHERE name=?1 AND baseDir=?4 AND ssh IS ?5
              ))
            RETURNING id
            """,
            [host, slot, now, base_dir, ssh]
          )

        case rows do
          [[id]] ->
            Txn.q(
              txn,
              """
              INSERT INTO account_home_epochs (accountId, epoch, path) VALUES (?1, ?2, ?3)
              ON CONFLICT(accountId) DO UPDATE SET epoch=excluded.epoch, path=excluded.path
              """,
              [id, epoch, path]
            )

            :ok

          [] ->
            {:error, :account_not_available_for_sign_in}
        end
      end
    end)
  end

  @doc false
  def retire_shared_claude_home(db, host) do
    DB.transaction(db, fn txn ->
      with :ok <- Tightbeam.AccountWriter.idle_in_txn(txn, "claude:shared@#{host}") do
        Txn.q(
          txn,
          """
          DELETE FROM account_home_epochs WHERE accountId IN (
            SELECT id FROM provider_accounts WHERE host=?1 AND harness='claude' AND slot='shared'
          )
          """,
          [host]
        )

        :ok
      end
    end)
  end

  def for_slot(db, host, harness, slot) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT #{@account_select} FROM provider_accounts WHERE host=?1 AND harness=?2 AND slot=?3",
        [host, to_string(harness), slot]
      )

    one(rows, &account_row/1)
  end

  @doc "Read the serving account and selection revision for a harness on a host."
  def serving(db \\ DB, harness, host) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT #{@serving_select} FROM account_serving WHERE harness = ?1 AND host = ?2",
        [to_string(harness), host]
      )

    one(rows, &Map.new(Enum.zip(@serving_fields, &1)))
  end

  @doc false
  def ensure_home_schema(db) do
    DB.execute(db, """
    CREATE TABLE IF NOT EXISTS account_home_epochs (
      accountId TEXT PRIMARY KEY NOT NULL REFERENCES provider_accounts (id) ON DELETE CASCADE,
      epoch TEXT NOT NULL,
      path TEXT NOT NULL
    )
    """)
  end

  @doc false
  def committed_claude_home(db, host, slot) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT home.epoch, home.path FROM account_home_epochs AS home
        JOIN provider_accounts AS account ON account.id = home.accountId
        WHERE account.host = ?1 AND account.harness = 'claude' AND account.slot = ?2
          AND account.loginState != 'removed'
        """,
        [host, slot]
      )

    one(rows, fn [epoch, path] -> %{epoch: epoch, path: path} end)
  end

  @doc false
  def ensure_pointer_schema(db) do
    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        :ok =
          Txn.exec(txn, """
          CREATE TABLE IF NOT EXISTS account_pointer_residency (
            pointerId INTEGER PRIMARY KEY REFERENCES harness_pointers (id) ON DELETE CASCADE,
            accountId TEXT NOT NULL REFERENCES provider_accounts (id),
            reportAfter INTEGER
          )
          """)

        if Txn.q(txn, "SELECT 1 FROM pragma_table_info('account_pointer_residency') WHERE name='reportAfter'") == [] do
          Txn.exec(txn, "ALTER TABLE account_pointer_residency ADD COLUMN reportAfter INTEGER")
        else
          :ok
        end
      end)

    :ok
  end

  @doc false
  def pointer_model_scope_in_txn(_txn, nil), do: {"shared", nil}

  def pointer_model_scope_in_txn(txn, %{id: pointer_id}) do
    if Txn.q(txn, "SELECT 1 FROM pragma_table_info('account_pointer_residency') WHERE name='reportAfter'") == [[1]] do
      case Txn.q(
             txn,
             """
             SELECT accounts.slot, resident.reportAfter FROM account_pointer_residency AS resident
             JOIN provider_accounts AS accounts ON accounts.id = resident.accountId
             WHERE resident.pointerId = ?1
             """,
             [pointer_id]
           ) do
        [[slot, report_after]] -> {slot, report_after}
        [] -> {"shared", nil}
      end
    else
      {"shared", nil}
    end
  end

  @doc false
  def bind_pointer_in_txn(txn, pointer_id, {account_id, report_after}) do
    Txn.q(
      txn,
      """
      INSERT INTO account_pointer_residency (pointerId, accountId, reportAfter)
      VALUES (?1, ?2, ?3)
      ON CONFLICT(pointerId) DO UPDATE SET accountId=excluded.accountId
      WHERE account_pointer_residency.accountId=excluded.accountId
      """,
      [pointer_id, account_id, report_after]
    )

    if Txn.changes(txn) == 1, do: :ok, else: {:error, :account_pointer_changed}
  end

  @doc false
  def pointer_account(db, session_key) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT resident.accountId FROM harness_pointers AS pointer
        LEFT JOIN account_pointer_residency AS resident ON resident.pointerId = pointer.id
        WHERE pointer.sessionKey = ?1 ORDER BY pointer.id DESC LIMIT 1
        """,
        [session_key]
      )

    one(rows, &hd/1)
  end

  @doc false
  def record_pointer_account(_db, _session_key, _harness_session_id, nil), do: :ok

  def record_pointer_account(db, session_key, harness_session_id, account_id) do
    case DB.transaction(db, fn txn ->
           case Tightbeam.Org.current_pointer_snapshot_in_txn(txn, session_key) do
             %{id: pointer_id, harness_session_id: ^harness_session_id} ->
               bind_pointer_in_txn(txn, pointer_id, {account_id, nil})

             _ ->
               {:error, :account_pointer_changed}
           end
         end) do
      {:ok, result} -> result
      {:error, _} = error -> error
    end
  end

  @doc "Select an eligible account at an expected serving revision; zero means no selection row."
  def use_account(db, account_id, revision) when is_integer(revision) and revision >= 0 do
    DB.transaction(db, fn txn ->
      case Txn.q(
             txn,
             """
             SELECT harness, host FROM provider_accounts
             WHERE id = ?1 AND loginState = 'signed_in' AND enabled = 1
             """,
             [account_id]
           ) do
        [[harness, host]] ->
          with {:ok, _} = selected <-
                 choose_serving_in_txn(txn, harness, host, account_id, revision, "operator") do
            :ok =
              Tightbeam.AccountSelection.request_probe_if_parked_in_txn(
                txn,
                account_id,
                System.system_time(:millisecond)
              )

            selected
          end

        [] ->
          {:error, :account_not_eligible}
      end
    end)
  end

  @doc false
  def choose_serving_in_txn(txn, harness, host, account_id, revision, reason) do
    now = System.system_time(:millisecond)

    case Txn.q(
           txn,
           "SELECT accountId, revision FROM account_serving WHERE harness = ?1 AND host = ?2",
           [harness, host]
         ) do
      [[^account_id, ^revision]] ->
        {:ok, revision}

      [[_previous, ^revision]] ->
        Txn.q(
          txn,
          """
          UPDATE account_serving
          SET previousAccountId = accountId, accountId = ?3, revision = revision + 1,
              reason = ?4, sinceAt = ?5
          WHERE harness = ?1 AND host = ?2 AND revision = ?6
          """,
          [harness, host, account_id, reason, now, revision]
        )

        Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
        {:ok, revision + 1}

      [] when revision == 0 ->
        Txn.q(
          txn,
          """
          INSERT INTO account_serving (harness, host, accountId, revision, reason, sinceAt)
          VALUES (?1, ?2, ?3, 1, ?4, ?5)
          """,
          [harness, host, account_id, reason, now]
        )

        Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
        {:ok, 1}

      _ ->
        {:error, :serving_revision_changed}
    end
  end

  @doc "Rename an account without changing its slot or existing login."
  def rename(db, id, label) when is_binary(label) do
    if String.trim(label) != "" and String.length(label) <= 80 do
      DB.transaction(db, fn txn ->
        case Txn.q(
               txn,
               """
               SELECT 1 FROM provider_accounts AS own JOIN provider_accounts AS other
                 ON own.host = other.host AND own.harness = other.harness
               WHERE own.id = ?1 AND other.id != own.id AND other.label = ?2
                 AND other.loginState != 'removed'
               """,
               [id, label]
             ) do
          [] -> update_active_account(txn, id, "label", label)
          _ -> {:error, :account_label_taken}
        end
      end)
    else
      {:error, :invalid_account_label}
    end
  end

  @doc "Include or exclude an account from account selection."
  def set_enabled(db, id, enabled) when is_boolean(enabled) do
    DB.transaction(db, &update_active_account(&1, id, "enabled", if(enabled, do: 1, else: 0)))
  end

  # The field comes from the closed call sites above, never the wire.
  defp update_active_account(txn, id, field, value) do
    now = System.system_time(:millisecond)

    Txn.q(
      txn,
      """
      UPDATE provider_accounts SET #{field} = ?2, updatedAt = ?3,
        rowVersion = MAX(rowVersion + 1, ?3)
      WHERE id = ?1 AND loginState != 'removed'
      """,
      [id, value, now]
    )

    if Txn.changes(txn) == 1 do
      Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
      :ok
    else
      {:error, :unknown_account}
    end
  end

  @doc "Remove an idle account from selection while retaining its credential files."
  def remove(db, id) do
    DB.transaction(db, fn txn ->
      case Txn.q(
             txn,
             "SELECT harness, host, slot FROM provider_accounts WHERE id = ?1 AND loginState != 'removed'",
             [id]
           ) do
        [[harness, host, slot]] ->
          if account_busy_in_txn?(txn, id, "#{harness}:#{slot}@#{host}") do
            {:error, :account_in_use}
          else
            remove_idle_account_in_txn(txn, id, harness, host)
          end

        [] ->
          {:error, :unknown_account}
      end
    end)
  end

  defp account_busy_in_txn?(txn, id, adapter_key) do
    Txn.q(
      txn,
      """
      SELECT 1 FROM turns WHERE accountId = ?1 AND status = 'running'
      UNION ALL
      SELECT 1 FROM harness_processes WHERE adapterKey = ?2 AND resolvedAt IS NULL
      UNION ALL
      SELECT 1 FROM account_writer_leases WHERE adapterKey = ?2
      LIMIT 1
      """,
      [id, adapter_key]
    ) != []
  end

  defp remove_idle_account_in_txn(txn, id, harness, host) do
    now = System.system_time(:millisecond)

    Txn.q(
      txn,
      """
      UPDATE provider_accounts SET loginState = 'removed', loginReason = 'removed_by_operator',
        enabled = 0, updatedAt = ?2, rowVersion = MAX(rowVersion + 1, ?2)
      WHERE id = ?1
      """,
      [id, now]
    )

    Txn.q(
      txn,
      """
      UPDATE account_limits SET clearedAt = ?2, clearCause = 'account_removed'
      WHERE accountId = ?1 AND clearedAt IS NULL
      """,
      [id, now]
    )

    Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)

    case Txn.q(
           txn,
           "SELECT revision FROM account_serving WHERE harness = ?1 AND host = ?2 AND accountId = ?3",
           [harness, host, id]
         ) do
      [[revision]] ->
        [[remaining]] =
          Txn.q(
            txn,
            "SELECT COUNT(*) FROM provider_accounts WHERE harness = ?1 AND host = ?2 AND loginState != 'removed'",
            [harness, host]
          )

        reason = if remaining == 0, do: "all_removed", else: "removed"
        {:ok, _} = choose_serving_in_txn(txn, harness, host, nil, revision, reason)
        :ok

      [] ->
        :ok
    end
  end

  @doc "List the observed limits for an account, newest first."
  def limits(db \\ DB, account_id) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT #{@limit_select} FROM account_limits WHERE accountId = ?1 ORDER BY observedAt DESC, id",
        [account_id]
      )

    Enum.map(rows, &Map.new(Enum.zip(@limit_fields, &1)))
  end

  @doc "Reserve a new account row or resolve an existing account for sign-in."
  def onboarding_target(db, host, provider, harness, selector, label) do
    case {selector, label} do
      {"new", label} when is_binary(label) ->
        if String.trim(label) != "" and String.length(label) <= 80 do
          reserve_onboarding_account(db, host, provider, harness, label)
        else
          {:error, :invalid_account_label}
        end

      {id, nil} when is_binary(id) and id != "new" ->
        case get(db, id) do
          %{
            "host" => ^host,
            "provider" => ^provider,
            "harness" => ^harness,
            "kind" => "subscription",
            "loginState" => state
          } = row
          when state != "removed" ->
            {:ok, row}

          _ ->
            {:error, :account_not_available_for_sign_in}
        end

      _ ->
        {:error, :invalid_account_selector}
    end
  end

  @doc false
  def check_sign_in_identity(db, account, identity) do
    current = account["identityKey"]
    staged = identity["identityKey"]

    cond do
      is_binary(current) and is_binary(staged) and current != staged ->
        {:error, :account_identity_changed}

      is_binary(staged) ->
        {:ok, rows} =
          DB.query(
            db,
            """
            SELECT id FROM provider_accounts
            WHERE host = ?1 AND provider = ?2 AND identityKey = ?3 AND id != ?4
              AND loginState != 'removed'
            ORDER BY signedInAt, id LIMIT 1
            """,
            [account["host"], account["provider"], staged, account["id"]]
          )

        case rows do
          [] when is_nil(current) ->
            {:ok,
             Map.put(identity, "identityUnverified", account["loginReason"] != "never_verified")}

          [] ->
            {:ok, identity}

          [[id]] ->
            {:error, {:duplicate_account, id}}
        end

      is_binary(current) ->
        {:ok, %{"identityKey" => current, "identityReason" => nil, "identityUnverified" => true}}

      true ->
        {:ok, Map.put(identity, "identityUnverified", true)}
    end
  end

  @doc false
  def mark_login_unusable_in_txn(txn, id, signed_in_at, now) do
    Txn.q(
      txn,
      """
      UPDATE provider_accounts SET loginState = 'needs_sign_in', loginReason = 'rejected_by_provider',
        updatedAt = ?2, rowVersion = MAX(rowVersion + 1, ?2)
      WHERE id = ?1 AND loginState = 'signed_in' AND kind='subscription' AND signedInAt IS ?3
      RETURNING harness,host,slot
      """,
      [id, now, signed_in_at]
    )
    |> case do
      [[harness, host, slot]] ->
        fact = "account-login:#{id}:#{signed_in_at || "initial"}"

        Txn.q(
          txn,
          "INSERT INTO account_login_failures (failureId,accountId,signedInAt,observedAt) VALUES (?1,?2,?3,?4)",
          [fact, id, signed_in_at, now]
        )

        Tightbeam.EventLog.lifecycle_in_txn(
          txn,
          "account_login_unusable",
          id,
          JSON.encode!(%{signedInAt: signed_in_at, reason: "rejected_by_provider"})
        )

        Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
        {:confirmed, %{id: id, harness: harness, host: host, slot: slot, evidence: fact}}

      [] ->
        :unchanged
    end
  end

  @doc false
  def mark_replacement_pending(db, account_id) do
    now = System.system_time(:millisecond)

    DB.transaction(db, fn txn ->
      Txn.q(
        txn,
        """
        UPDATE provider_accounts
        SET loginState=CASE
              WHEN loginState='needs_sign_in' AND loginReason='never_verified' AND signedInAt IS NULL
              THEN loginState ELSE 'unknown' END,
            loginReason='never_verified',updatedAt=?2,rowVersion=MAX(rowVersion+1,?2)
        WHERE id=?1 AND loginState!='removed'
        """,
        [account_id, now]
      )

      if Txn.changes(txn) == 1, do: :ok, else: {:error, :account_not_available_for_sign_in}
    end)
  end

  @doc false
  def mark_signed_in(db, account_id, identity, kind \\ nil, home \\ nil)
      when kind in [nil, :subscription, :api_key] do
    now = System.system_time(:millisecond)

    DB.transaction(db, fn txn ->
      Txn.q(
        txn,
        """
        UPDATE provider_accounts
        SET loginState = 'signed_in', loginReason = 'ok', kind = COALESCE(?5, kind),
            identityKey = ?2, identityReason = ?3,
            enabled = CASE WHEN loginState='needs_sign_in' AND loginReason='never_verified'
                           THEN 1 ELSE enabled END,
            signedInAt = MAX(COALESCE(signedInAt,0)+1, ?4),
            updatedAt = ?4, rowVersion = MAX(rowVersion + 1, ?4)
        WHERE id = ?1 AND loginState != 'removed'
        """,
        [
          account_id,
          identity["identityKey"],
          identity["identityReason"],
          now,
          kind && to_string(kind)
        ]
      )

      if Txn.changes(txn) == 1 do
        publish_claude_home_in_txn(txn, account_id, home)
        Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
        Tightbeam.AccountSelection.request_probe_if_parked_in_txn(txn, account_id, now)
      else
        {:error, :account_not_available_for_sign_in}
      end
    end)
  end

  defp publish_claude_home_in_txn(_txn, _id, nil), do: :ok

  defp publish_claude_home_in_txn(txn, id, :canonical) do
    Txn.q(txn, "DELETE FROM account_home_epochs WHERE accountId = ?1", [id])
  end

  defp publish_claude_home_in_txn(txn, id, %{epoch: epoch, path: path}) do
    Txn.q(
      txn,
      """
      INSERT INTO account_home_epochs (accountId, epoch, path)
      SELECT id, ?2, ?3 FROM provider_accounts
      WHERE id = ?1 AND harness = 'claude' AND kind = 'subscription'
      ON CONFLICT(accountId) DO UPDATE SET epoch = excluded.epoch, path = excluded.path
      """,
      [id, epoch, path]
    )
  end

  def confirmed_login_failure_in_txn(txn, id, signed_in_at) do
    case Txn.q(
           txn,
           """
           SELECT failure.failureId FROM account_login_failures failure
           JOIN provider_accounts account ON account.id=failure.accountId
           WHERE account.id=?1 AND account.signedInAt IS ?2 AND failure.signedInAt IS ?2
             AND account.loginState='needs_sign_in' AND account.loginReason='rejected_by_provider'
           """,
           [id, signed_in_at]
         ) do
      [[failure_id]] -> failure_id
      [] -> nil
    end
  end

  defp reserve_onboarding_account(db, host, provider, harness, label) do
    id = "acct_" <> Id.uuid4()
    now = System.system_time(:millisecond)

    case DB.transaction(db, fn txn ->
           Txn.q(
             txn,
             """
             INSERT INTO provider_accounts
               (id, host, provider, harness, label, kind, slot, loginState, loginReason,
                identityReason, enabled, updatedAt, rowVersion)
             VALUES (?1, ?2, ?3, ?4, ?5, 'subscription', ?1, 'needs_sign_in',
                     'never_verified', 'not_checked', 0, ?6, ?6)
             ON CONFLICT (host, harness, label) WHERE loginState != 'removed' DO NOTHING
             """,
             [id, host, provider, harness, label, now]
           )

           if Txn.changes(txn) == 1, do: :reserved, else: :label_taken
         end) do
      {:ok, :reserved} -> {:ok, get(db, id)}
      {:ok, :label_taken} -> {:error, :account_label_taken}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  def shared_id(db, harness, host) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT id FROM provider_accounts WHERE host = ?1 AND harness = ?2 AND slot = 'shared'",
        [host, to_string(harness)]
      )

    one(rows, &hd/1)
  end

  @doc false
  def record_existing_shared(
        db,
        host,
        provider,
        harness,
        kind,
        state,
        reason,
        signed_in_at,
        registration \\ nil
      ) do
    account_id = "acct_" <> Id.uuid4()
    now = System.system_time(:millisecond)
    {base_dir, ssh} = registration || {nil, nil}

    DB.transaction(db, fn txn ->
      # A replaced remote worker can finish a read from the old directory after
      # registration changes. Check the source and publish the slot atomically.
      Txn.q(
        txn,
        """
        INSERT INTO provider_accounts
          (id, host, provider, harness, label, kind, slot, loginState, loginReason,
           identityReason, enabled, signedInAt, updatedAt, rowVersion)
        SELECT ?1, ?2, ?3, ?4, 'default', ?5, 'shared', ?6, ?7,
               'not_checked', 1, ?8, ?9, ?9
        WHERE ?10 IS NULL OR EXISTS (
          SELECT 1 FROM hosts WHERE name=?2 AND baseDir=?10 AND ssh IS ?11
        )
        ON CONFLICT (host, harness, slot) DO NOTHING
        """,
        [
          account_id,
          host,
          to_string(provider),
          to_string(harness),
          to_string(kind),
          state,
          reason,
          signed_in_at,
          now,
          base_dir,
          ssh
        ]
      )

      if Txn.changes(txn) == 1 do
        Txn.q(
          txn,
          """
          INSERT INTO account_serving (harness, host, accountId, revision, reason, sinceAt)
          VALUES (?1, ?2, ?3, 1, 'initial', ?4)
          """,
          [to_string(harness), host, account_id, now]
        )
      end

      :ok
    end)
  end

  if Mix.env() == :test do
    # The crash test stops this VM after the schema writes, before COMMIT.
    defp schema_checkpoint do
      if checkpoint = Application.get_env(:tightbeam, :provider_schema_checkpoint) do
        checkpoint.()
      end
    end
  else
    defp schema_checkpoint, do: :ok
  end

  defp account_row(values) do
    @account_fields
    |> Enum.zip(values)
    |> Map.new()
    |> Map.update!("enabled", &(&1 == 1))
  end

  defp one([], _decode), do: nil
  defp one([row], decode), do: decode.(row)
end
