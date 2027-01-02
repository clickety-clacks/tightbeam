defmodule Tightbeam.AccountWriter do
  @moduledoc false

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn
  alias Tightbeam.Harness
  alias Tightbeam.Harness.Support

  @launch_grace_ms 2_000

  @doc "Whether sign-in homes have account writers on this installation."
  defdelegate enabled?(config), to: Tightbeam.FeatureFlags, as: :account_writers?

  @doc """
  The name a home's writers and launches meet under. A session's own process
  runs in the home of its harness's shared login.
  """
  def home_key(key) do
    {harness, slot, host} =
      if match?({:session, _}, Harness.adapter_key_scope(key)),
        do: Tightbeam.Placement.placement_adapter_key(key),
        else: key

    slot =
      case String.split(to_string(slot), ":", parts: 3) do
        ["recovery", account_slot, _nonce] -> account_slot
        _ -> slot
      end

    "#{harness}:#{slot}@#{host}"
  end

  def ensure_schema(db) do
    DB.execute(db, """
    CREATE TABLE IF NOT EXISTS account_writer_leases (
      adapterKey TEXT PRIMARY KEY NOT NULL,
      leaseId TEXT NOT NULL UNIQUE,
      acquiredAt INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS account_writer_replacements (
      leaseId TEXT PRIMARY KEY REFERENCES account_writer_leases(leaseId) ON DELETE CASCADE,
      launched INTEGER NOT NULL DEFAULT 0 CHECK(launched IN (0,1))
    );
    CREATE TABLE IF NOT EXISTS account_writer_launches (
      launchId TEXT PRIMARY KEY REFERENCES harness_processes(launchId) ON DELETE CASCADE
    );
    """)
  end

  def track_launch(txn, launch_id) do
    Txn.q(txn, "INSERT INTO account_writer_launches (launchId) VALUES (?1)", [launch_id])
  end

  def managed_launch?(db, launch_id) do
    case DB.query(db, "SELECT 1 FROM sqlite_schema WHERE name='account_writer_launches'") do
      {:ok, []} ->
        false

      {:ok, [[1]]} ->
        {:ok, rows} =
          DB.query(db, "SELECT 1 FROM account_writer_launches WHERE launchId=?1", [launch_id])

        rows != []
    end
  end

  # With sign-in renewal on, launches still settle an interrupted renewal's
  # lease; only a replacement sign-in's lease needs provider accounts to settle.
  def assert_opt_out_safe!(db) do
    table =
      if Tightbeam.FeatureFlags.sign_in_renewal?(),
        do: "account_writer_replacements",
        else: "account_writer_leases"

    {:ok, writer_schema} =
      DB.query(db, "SELECT 1 FROM sqlite_schema WHERE name=?1", [table])

    if writer_schema != [] do
      {:ok, outstanding} = DB.query(db, "SELECT 1 FROM #{table} LIMIT 1")

      if outstanding != [] do
        raise Tightbeam.Schema.ShapeError,
          message:
            "cannot disable provider accounts while a credential writer lease remains unsettled" <>
              " (nor sign-in renewal; start with TIGHTBEAM_SIGN_IN_RENEWAL on and run a turn" <>
              " on the harness whose sign-in was being renewed to settle it)"
      end
    end

    :ok
  end

  def run(db, adapter_key, target, home, command, opts \\ [])

  def run(db, adapter_key, target, home, argv, opts) when is_list(argv) and argv != [] do
    run(db, adapter_key, target, home, fn -> argv end, opts)
  end

  def run(db, adapter_key, target, home, build, opts) when is_function(build, 0) do
    reconcile(db, adapter_key, target, home)

    with {:ok, {:ok, lease}} <- reserve(db, adapter_key) do
      case prepare_command(db, adapter_key, lease, build) do
        {:ok, argv} ->
          receipt = receipt_path(home, lease)
          result = execute(target, home, lease, receipt, argv, opts)

          case reconcile_lease(db, adapter_key, target, receipt, lease) do
            :settled -> {:ok, result}
            :unconfirmed -> {:error, :unconfirmed_writer_settlement}
          end

        {:error, _} = error ->
          error
      end
    else
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp prepare_command(db, key, lease, build) do
    case build.() do
      [_ | _] = argv ->
        {:ok, argv}

      {:error, _} = error ->
        _ = settle(db, key, lease)
        error

      _ ->
        _ = settle(db, key, lease)
        {:error, :invalid_writer_command}
    end
  catch
    kind, reason ->
      stacktrace = __STACKTRACE__
      _ = settle(db, key, lease)
      :erlang.raise(kind, reason, stacktrace)
  end

  def reserve_replacement(db, key, target, home) do
    # Only the serialized credential lifecycle may replace an earlier reservation.
    with {:ok, previous} <- recover_replacement(db, key, target, home) do
      lease = Tightbeam.Id.uuid4()

      case DB.transaction(db, fn txn ->
             if previous, do: delete_lease_in_txn(txn, key, previous)

             if reserved?(txn, key) do
               {:error, :credential_writer_active}
             else
               put_lease_in_txn(txn, key, lease)
               Txn.q(txn, "INSERT INTO account_writer_replacements(leaseId) VALUES (?1)", [lease])
               {:ok, lease}
             end
           end) do
        {:ok, result} -> result
        {:error, _} = error -> error
      end
    end
  end

  defp recover_replacement(db, key, target, home) do
    case DB.query(
           db,
           """
           SELECT lease.leaseId,replacement.launched,lease.acquiredAt
           FROM account_writer_leases lease
           JOIN account_writer_replacements replacement ON replacement.leaseId=lease.leaseId
           WHERE lease.adapterKey=?1
           """,
           [key]
         ) do
      {:ok, [[lease, launched, acquired_at]]} ->
        receipt = receipt_path(home, lease)

        if launched == 0 or terminal_receipt?(target, receipt, lease) or
             revoke_stale_on_host(target, home, receipt, acquired_at) do
          {:ok, lease}
        else
          {:error, :unconfirmed_writer_settlement}
        end

      {:ok, []} ->
        reconcile(db, key, target, home)
        {:ok, nil}

      {:error, _} = error ->
        error
    end
  end

  def run_replacement(db, key, target, home, lease, argv) do
    case DB.transaction(db, fn txn ->
           if adapter_unresolved_in_txn?(txn, key) do
             {:error, :adapter_unresolved}
           else
             Txn.q(
               txn,
               """
               UPDATE account_writer_replacements SET launched=1
               WHERE launched=0 AND leaseId=?2 AND EXISTS (
                 SELECT 1 FROM account_writer_leases WHERE adapterKey=?1 AND leaseId=?2
               )
               """,
               [key, lease]
             )

             if Txn.changes(txn) == 1, do: :ok, else: {:error, :credential_writer_active}
           end
         end) do
      {:ok, :ok} ->
        receipt = receipt_path(home, lease)
        result = execute(target, home, lease, receipt, argv, [])

        if terminal_receipt?(target, receipt, lease),
          do: {:ok, result},
          else: {:error, :unconfirmed_writer_settlement}

      {:ok, {:error, _} = error} ->
        error

      {:error, _} = error ->
        error
    end
  end

  defp execute(target, home, lease, receipt, argv, opts) do
    helper = Path.join(target.host_config[:cli_bin] || target.cli_bin, "tightbeam")

    command = [
      helper,
      "harness-exec",
      receipt <> ".identity",
      lease,
      "--writer-lock",
      Tightbeam.Homes.account_writer_lock(home),
      "--writer-receipt",
      receipt,
      "--" | argv
    ]

    runner = Keyword.get(opts, :run_command, target.sh)
    runner.(on_host(target, command))
  end

  def reconcile(db, adapter_key, target, home) do
    with {:ok, [[lease, acquired_at]]} <-
           DB.query(
             db,
             """
             SELECT leaseId, acquiredAt FROM account_writer_leases ordinary WHERE adapterKey=?1
               AND NOT EXISTS (
                 SELECT 1 FROM account_writer_replacements replacement WHERE replacement.leaseId=ordinary.leaseId
               )
             """,
             [adapter_key]
           ) do
      receipt = receipt_path(home, lease)

      case reconcile_lease(db, adapter_key, target, receipt, lease) do
        :unconfirmed ->
          if revoke_stale_on_host(target, home, receipt, acquired_at) and
               match?({:ok, _}, settle(db, adapter_key, lease)),
             do: :settled,
             else: :unconfirmed

        :settled ->
          :settled
      end
    else
      _ -> :unconfirmed
    end
  end

  defp revoke_stale_on_host(target, home, receipt, acquired_at) do
    acquired_at <= System.system_time(:millisecond) - @launch_grace_ms and
      revoke_on_host(target, home, receipt)
  end

  defp revoke_on_host(target, home, receipt) do
    helper = Path.join(target.host_config[:cli_bin] || target.cli_bin, "tightbeam")

    command = [
      helper,
      "harness-writer-revoke",
      Tightbeam.Homes.account_writer_lock(home),
      receipt
    ]

    match?({_output, 0}, target.sh.(on_host(target, command)))
  end

  defp reconcile_lease(db, key, target, receipt, lease) do
    if terminal_receipt?(target, receipt, lease) do
      {:ok, _} = settle(db, key, lease)
      :settled
    else
      :unconfirmed
    end
  end

  defp terminal_receipt?(target, receipt, lease) do
    with {bytes, 0} <- target.sh.(on_host(target, ["cat", receipt])),
         true <- valid_receipt?(lease, bytes) do
      true
    else
      _ ->
        with {bytes, 0} <- target.sh.(on_host(target, ["cat", receipt <> ".identity.failed"])),
             ["tightbeam-launch-failed-v1", ^lease, step, status] <- String.split(bytes, "\t"),
             true <- step in ~w(fork session leader boot start_time write writer_lock),
             {code, "\n"} when code > 0 and code <= 255 <- Integer.parse(status) do
          true
        else
          _ -> false
        end
    end
  end

  defp receipt_path(home, lease),
    do: Path.join([home, ".tightbeam", "account-writers", lease <> ".done"])

  defp on_host(%{host_config: %{ssh: nil}}, command), do: command

  defp on_host(%{host_config: %{ssh: destination}}, command) do
    ["ssh" | Support.ssh_opts()] ++
      [destination, Enum.map_join(command, " ", &Support.shell_quote/1)]
  end

  def reserve(db, adapter_key) do
    lease = Tightbeam.Id.uuid4()

    DB.transaction(db, fn txn ->
      with :ok <- idle_in_txn(txn, adapter_key) do
        Txn.q(txn, "INSERT INTO account_writer_leases VALUES (?1, ?2, ?3)", [
          adapter_key,
          lease,
          System.system_time(:millisecond)
        ])

        {:ok, lease}
      end
    end)
  end

  def idle_in_txn(txn, adapter_key) do
    cond do
      reserved?(txn, adapter_key) ->
        {:error, :credential_writer_active}

      adapter_unresolved_in_txn?(txn, adapter_key) ->
        {:error, :adapter_unresolved}

      true ->
        :ok
    end
  end

  defp put_lease_in_txn(txn, key, lease) do
    Txn.q(txn, "INSERT INTO account_writer_leases VALUES (?1, ?2, ?3)", [
      key,
      lease,
      System.system_time(:millisecond)
    ])
  end

  defp adapter_unresolved_in_txn?(txn, key) do
    txn
    |> Txn.q("SELECT adapterKey, harness, preset, host FROM harness_processes WHERE resolvedAt IS NULL")
    |> Enum.any?(fn [adapter_key, harness, preset, host] ->
      adapter_key == key or process_home_key(harness, preset, host) == key
    end)
  end

  defp process_home_key(harness, preset, host) do
    if module = Harness.known_module(harness), do: home_key({module.id(), preset, host})
  end

  @replacement_sql """
  SELECT 1 FROM account_writer_leases lease
  JOIN account_writer_replacements replacement ON replacement.leaseId=lease.leaseId
  WHERE lease.adapterKey=?1
  """

  def replacing?(%Txn{} = txn, key) do
    Txn.q(txn, "SELECT 1 FROM sqlite_master WHERE name='account_writer_replacements'") == [[1]] and
      Txn.q(txn, @replacement_sql, [key]) != []
  end

  def replacing?(db, key), do: DB.query(db, @replacement_sql, [key]) == {:ok, [[1]]}

  def reserved?(txn, adapter_key) do
    Txn.q(txn, "SELECT 1 FROM account_writer_leases WHERE adapterKey = ?1", [adapter_key]) != []
  end

  def settle_from_receipt(db, adapter_key, lease, receipt) do
    if valid_receipt?(lease, receipt) do
      settle(db, adapter_key, lease)
    else
      {:error, :unconfirmed_writer_settlement}
    end
  end

  defp valid_receipt?(lease, receipt) do
    with ["tightbeam-account-writer-v1", ^lease, status] <- String.split(receipt, "\t"),
         {code, "\n"} when code >= 0 and code <= 255 <- Integer.parse(status) do
      true
    else
      _ -> false
    end
  end

  # Call only after the owning host proves that the writer is finished or never started.
  def settle(db, adapter_key, lease, on_settle \\ fn _txn -> :ok end) do
    DB.transaction(db, fn txn ->
      delete_lease_in_txn(txn, adapter_key, lease)

      if Txn.changes(txn) == 1 do
        :ok = on_settle.(txn)
        true
      else
        false
      end
    end)
  end

  defp delete_lease_in_txn(txn, key, lease) do
    Txn.q(txn, "DELETE FROM account_writer_leases WHERE adapterKey=?1 AND leaseId=?2", [
      key,
      lease
    ])
  end
end
