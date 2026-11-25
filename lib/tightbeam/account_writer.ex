defmodule Tightbeam.AccountWriter do
  @moduledoc false

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn
  alias Tightbeam.Harness.Support

  @launch_grace_ms 2_000

  def ensure_schema(db) do
    DB.execute(db, """
    CREATE TABLE IF NOT EXISTS account_writer_leases (
      adapterKey TEXT PRIMARY KEY NOT NULL,
      leaseId TEXT NOT NULL UNIQUE,
      acquiredAt INTEGER NOT NULL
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

  def assert_opt_out_safe!(db) do
    {:ok, writer_schema} =
      DB.query(db, "SELECT 1 FROM sqlite_schema WHERE name='account_writer_leases'")

    if writer_schema != [] do
      {:ok, outstanding} = DB.query(db, "SELECT 1 FROM account_writer_leases LIMIT 1")

      if outstanding != [] do
        raise Tightbeam.Schema.ShapeError,
          message:
            "cannot disable provider accounts while a credential writer lease remains unsettled"
      end
    end

    :ok
  end

  def run(db, adapter_key, target, home, argv, opts \\ []) when is_list(argv) and argv != [] do
    reconcile(db, adapter_key, target, home)

    with {:ok, {:ok, lease}} <- reserve(db, adapter_key) do
      receipt = receipt_path(home, lease)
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
      result = runner.(on_host(target, command))

      case reconcile_lease(db, adapter_key, target, receipt, lease) do
        :settled -> {:ok, result}
        :unconfirmed -> {:error, :unconfirmed_writer_settlement}
      end
    else
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  def reconcile(db, adapter_key, target, home) do
    with {:ok, [[lease, acquired_at]]} <-
           DB.query(
             db,
             "SELECT leaseId, acquiredAt FROM account_writer_leases WHERE adapterKey = ?1",
             [
               adapter_key
             ]
           ) do
      receipt = receipt_path(home, lease)

      case reconcile_lease(db, adapter_key, target, receipt, lease) do
        :unconfirmed ->
          if acquired_at <= System.system_time(:millisecond) - @launch_grace_ms and
               revoke_on_host(target, home, receipt) and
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
    with {bytes, 0} <- target.sh.(on_host(target, ["cat", receipt])),
         {:ok, _} <- settle_from_receipt(db, key, lease, bytes) do
      :settled
    else
      _ ->
        with {bytes, 0} <- target.sh.(on_host(target, ["cat", receipt <> ".identity.failed"])),
             ["tightbeam-launch-failed-v1", ^lease, step, status] <- String.split(bytes, "\t"),
             true <- step in ~w(fork session leader boot start_time write writer_lock),
             {code, "\n"} when code > 0 and code <= 255 <- Integer.parse(status),
             {:ok, _} <- settle(db, key, lease) do
          :settled
        else
          _ -> :unconfirmed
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

      Txn.q(
        txn,
        "SELECT 1 FROM harness_processes WHERE adapterKey = ?1 AND resolvedAt IS NULL LIMIT 1",
        [adapter_key]
      ) != [] ->
        {:error, :adapter_unresolved}

      true ->
        :ok
    end
  end

  def reserved?(txn, adapter_key) do
    Txn.q(txn, "SELECT 1 FROM account_writer_leases WHERE adapterKey = ?1", [adapter_key]) != []
  end

  def settle_from_receipt(db, adapter_key, lease, receipt) do
    with ["tightbeam-account-writer-v1", ^lease, status] <- String.split(receipt, "\t"),
         {code, "\n"} when code >= 0 and code <= 255 <- Integer.parse(status) do
      settle(db, adapter_key, lease)
    else
      _ -> {:error, :unconfirmed_writer_settlement}
    end
  end

  # Call only after the owning host proves that the writer is finished or never started.
  def settle(db, adapter_key, lease) do
    DB.transaction(db, fn txn ->
      Txn.q(txn, "DELETE FROM account_writer_leases WHERE adapterKey = ?1 AND leaseId = ?2", [
        adapter_key,
        lease
      ])

      Txn.changes(txn) == 1
    end)
  end
end
