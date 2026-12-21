defmodule Tightbeam.E2E.DatabaseStopTest do
  # An orderly packaged stop folds the write-ahead log back into state.db and
  # closes the database cleanly, so the stopped store is the database file
  # alone. When a connection outside the gateway is still reading the log, the
  # checkpoint cannot finish: the stop goes on anyway, the log is kept, and
  # the next start replays it with nothing lost.
  use Tightbeam.E2E.Case, area: "restart-recovery"

  alias Exqlite.Sqlite3
  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.Sandbox

  test "an orderly stop checkpoints the write-ahead log and the data survives restart",
       context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    target = create_stream!(ctx, "Stop checkpoint")
    db = Path.join(ctx.base_dir, "state.db")

    assert wal_size(db) > 0, "the running gateway has no write-ahead log to checkpoint"

    client = SimClient.disconnect(ctx.client)

    while_stopped = fn ->
      # SQLite removes the log only after checkpointing it on the last close.
      assert wal_size(db) == 0, "state.db-wal left after the stop: #{wal_size(db)} bytes"
      assert [%{"n" => 1}] = file_only_query(db, session_count(target))
      :ok
    end

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, while_stopped)
    ctx = reconnect(ctx, client, sandbox)

    assert [%{"n" => 1}] = Substrate.query(ctx.base_dir, session_count(target))
    _ = create_stream!(ctx, "After stop checkpoint")
    assert_rows(ctx, rows)
  end

  @tag stands_in: "an outside program reading the database during the stop"
  test "a checkpoint an outside reader blocks does not hold up the stop", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    target = create_stream!(ctx, "Blocked checkpoint")
    db = Path.join(ctx.base_dir, "state.db")
    log_path = ctx.sandbox.gateway.log_path

    # A read transaction held open across the stop pins the log.
    {:ok, reader} = Sqlite3.open(db, mode: :readonly)
    :ok = Sqlite3.execute(reader, "BEGIN")
    {:ok, stmt} = Sqlite3.prepare(reader, "SELECT COUNT(*) FROM sessions")
    {:row, [_]} = Sqlite3.step(reader, stmt)
    :ok = Sqlite3.release(reader, stmt)

    client = SimClient.disconnect(ctx.client)

    try do
      while_stopped = fn ->
        assert wal_size(db) > 0, "the blocked checkpoint emptied the write-ahead log"

        assert File.read!(log_path) =~ "database stop checkpoint incomplete",
               "the gateway did not report the incomplete stop checkpoint"

        :ok
      end

      {:ok, sandbox} = Sandbox.restart(ctx.sandbox, while_stopped)
      ctx = reconnect(ctx, client, sandbox)

      assert [%{"n" => 1}] = Substrate.query(ctx.base_dir, session_count(target))
      _ = create_stream!(ctx, "After blocked checkpoint")
      assert_rows(ctx, rows)
    after
      _ = Sqlite3.execute(reader, "ROLLBACK")
      _ = Sqlite3.close(reader)
    end
  end

  defp create_stream!(ctx, name) do
    {status, created} =
      SimClient.post_json(ctx.client, "/api/streams", %{
        "displayName" => name,
        "idempotencyKey" => "e2e-db-stop-#{System.unique_integer([:positive])}"
      })

    target = get_in(created, ["stream", "sessionKey"]) || created["sessionKey"]

    assert status in [200, 201] and is_binary(target),
           "stream create: #{status} #{inspect(created)}"

    target
  end

  defp reconnect(ctx, client, sandbox) do
    {:ok, client} =
      SimClient.connect(ctx.host, ctx.port, client.token,
        device_id: client.device_id,
        timeout: 30_000
      )

    %{ctx | client: client, gateway: sandbox.gateway, sandbox: sandbox}
  end

  defp session_count(key),
    do: "SELECT COUNT(*) AS n FROM sessions WHERE sessionKey = '#{key}'"

  defp wal_size(db) do
    case File.stat(db <> "-wal") do
      {:ok, %{size: size}} -> size
      {:error, :enoent} -> 0
    end
  end

  # Reads state.db alone, ignoring any write-ahead log beside it, so a row
  # found here was checkpointed into the database file.
  defp file_only_query(db, sql) do
    case System.cmd("sqlite3", ["-json", "file:#{db}?immutable=1", sql], stderr_to_stdout: true) do
      {"", 0} -> []
      {output, 0} -> JSON.decode!(output)
      {output, code} -> flunk("sqlite3 failed (#{code}) for #{sql}: #{output}")
    end
  end
end
