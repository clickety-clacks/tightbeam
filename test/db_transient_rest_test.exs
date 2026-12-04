defmodule Tightbeam.DBTransientRestTest do
  use Tightbeam.TestCase, async: false

  import Plug.Test
  import Plug.Conn

  alias Tightbeam.{DB, Devices, Gateway, Model, Org}
  alias Tightbeam.Wire.Router

  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    prepared = Tightbeam.GuardRuntimeFixture.prepare!(tmp, "schema_shape_runtime.exs")
    tmp = prepared.base
    path = Path.join(tmp, "state.db")

    db =
      start_supervised!(
        {DB, path: path, name: nil, guard_inputs: [], payload_root: prepared.payload}
      )

    :ok = ensure_all_schemas(db)

    {:paired, device} =
      Devices.pair(db, %{
        device_id: "test-device",
        claimed_name: "Test",
        platform: nil,
        model: nil
      })

    session =
      Org.create(db, %{
        session_key: "test-session",
        display_name: "Test",
        owner_user_id: device.user_id,
        origin: "user:#{device.user_id}",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    registry = start_supervised!({Tightbeam.ConnRegistry, name: nil})

    opts =
      Router.init(
        db: db,
        base_dir: tmp,
        cli_token: "test-token",
        handlers: Gateway.handlers(%{db: db, base_dir: tmp, conn_registry: registry})
      )

    %{db: db, path: path, tmp: tmp, device: device, session: session, opts: opts}
  end

  test "a locked writer refuses a human post and upload retryably without metadata commits",
       ctx do
    before = durable_counts(ctx.db)
    {:ok, locker} = Exqlite.Sqlite3.open(ctx.path)
    :ok = Exqlite.Sqlite3.execute(locker, "BEGIN IMMEDIATE")
    on_exit(fn -> Exqlite.Sqlite3.close(locker) end)
    :ok = DB.execute(ctx.db, "PRAGMA busy_timeout=20")

    post = send_post(ctx)
    assert_retryable(post)
    assert durable_counts(ctx.db) == before

    upload_path = Path.join(ctx.tmp, "upload")
    File.write!(upload_path, "test")
    upload = %Plug.Upload{path: upload_path, filename: "test.txt", content_type: "text/plain"}

    response =
      conn(:post, "/upload", %{"file" => upload})
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(ctx.opts)

    assert_retryable(response)
    assert durable_counts(ctx.db) == before

    :ok = Exqlite.Sqlite3.execute(locker, "ROLLBACK")

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE clientMessageId='c_retry'")

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM assets")

    # The same post can now be retried, and repeating its client identity still
    # records exactly one message. The refused upload left no metadata to repeat.
    assert send_post(ctx).status == 200
    assert send_post(ctx).status == 200

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE clientMessageId='c_retry'")

    retried_upload =
      conn(:post, "/upload", %{"file" => upload})
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(ctx.opts)

    assert retried_upload.status == 200
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM assets")
  end

  test "a rolled-back deadline is retryable but a deadline after an earlier commit is not", ctx do
    :ok = DB.execute(ctx.db, "CREATE TABLE retry_rows(id INTEGER)")

    for prior_commit? <- [false, true] do
      before = durable_counts(ctx.db)

      handler = fn _ ->
        if prior_commit? do
          {:ok, _} = DB.transaction(ctx.db, &DB.Txn.q(&1, "INSERT INTO retry_rows VALUES(1)"))
        end

        {:ok, _} =
          DB.transaction(ctx.db, fn txn ->
            DB.Txn.q(txn, "INSERT INTO retry_rows VALUES(2)")
            # Force expiry at the next statement, after the write. The real
            # deadline guard raises and the owner confirms rollback without
            # racing its reply against transaction_until's caller timeout.
            expired = %{txn | deadline: System.monotonic_time(:millisecond) - 1}
            DB.Txn.q(expired, "SELECT 1")
          end)

        %{ok: true}
      end

      opts =
        Router.init(
          db: ctx.db,
          cli_token: "test-token",
          handlers: %{"work-item-create" => handler}
        )

      request =
        conn(
          :post,
          "/agent/dispatch",
          JSON.encode!(%{
            verb: "work-item-create",
            asUser: ctx.device.user_id,
            params: %{title: "test"}
          })
        )
        |> put_req_header("authorization", "Bearer test-token")
        |> put_req_header(
          "x-tightbeam-cli-version",
          Tightbeam.CliCompatibility.required_version()
        )

      if prior_commit? do
        assert_raise Plug.Conn.WrapperError, fn -> Router.call(request, opts) end
      else
        assert_retryable(Router.call(request, opts))
        assert {:ok, []} = DB.query(ctx.db, "SELECT id FROM retry_rows")
        assert durable_counts(ctx.db) == before
      end
    end

    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT id FROM retry_rows")
  end

  test "a real transaction caller timeout is not converted to a retryable refusal", ctx do
    :ok = DB.execute(ctx.db, "CREATE TABLE timeout_rows(id INTEGER)")
    parent = self()
    on_exit(fn -> send(ctx.db, :release_timed_out_transaction) end)

    handler = fn _ ->
      result =
        DB.transaction_until(
          ctx.db,
          fn txn ->
            DB.Txn.q(txn, "INSERT INTO timeout_rows VALUES(1)")
            send(parent, :timeout_callback_started)
            receive do: (:release_timed_out_transaction -> :done)
          end,
          System.monotonic_time(:millisecond) + 1_000
        )

      send(
        parent,
        {:caller_timed_out, self(), result, Tightbeam.RequestContext.db_effect_possible?()}
      )

      receive do: (:finish_timeout_request -> :ok)
      {:ok, _} = result
      %{ok: true}
    end

    request = Task.async(fn -> call_handler(ctx, handler) end)
    assert_receive :timeout_callback_started

    assert_receive {:caller_timed_out, caller, {:error, %DB.DeadlineExceeded{} = error}, true},
                   5_000

    refute DB.transient_error?(error)

    # The caller has already timed out while the owner still holds the write.
    # Release it only now; its deadline check must roll the transaction back.
    send(ctx.db, :release_timed_out_transaction)
    assert {:ok, :barrier} = DB.transaction(ctx.db, fn _ -> :barrier end)
    assert {:ok, []} = DB.query(ctx.db, "SELECT id FROM timeout_rows")
    send(caller, :finish_timeout_request)
    response = Task.await(request)
    assert response.status == 500
    assert JSON.decode!(response.resp_body)["error"]["code"] == "server_error"
    assert get_resp_header(response, "retry-after") == []
  end

  test "recognition timeout after the primary commit returns success, never a retry refusal",
       ctx do
    :ok = DB.execute(ctx.db, "CREATE TABLE recognition_rows(id INTEGER)")
    previous = Application.fetch_env(:tightbeam, :db_call_timeout_ms)
    Application.put_env(:tightbeam, :db_call_timeout_ms, 1_000)

    on_exit(fn ->
      send(ctx.db, :release_recognition)

      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :db_call_timeout_ms, value)
        :error -> Application.delete_env(:tightbeam, :db_call_timeout_ms)
      end
    end)

    parent = self()

    handler = fn _ ->
      result =
        DB.transaction_then(
          ctx.db,
          fn txn ->
            DB.Txn.q(txn, "INSERT INTO recognition_rows VALUES(1)")
            %{id: "wi_committed"}
          end,
          fn txn, result ->
            DB.Txn.q(txn, "INSERT INTO recognition_rows VALUES(2)")
            send(parent, :recognition_started)
            receive do: (:release_recognition -> result)
          end,
          id: "recognition-timeout",
          next_at: System.system_time(:millisecond) + 60_000
        )

      send(
        parent,
        {:recognition_fallback, self(), result, Tightbeam.RequestContext.db_effect_possible?()}
      )

      receive do: (:finish_recognition_request -> :ok)
      {:ok, committed} = result
      committed
    end

    request = Task.async(fn -> call_handler(ctx, handler) end)
    assert_receive :recognition_started
    assert_receive {:recognition_fallback, caller, {:ok, %{id: "wi_committed"}}, true}, 5_000
    # WAL readers see the primary commit while the recognition write is still
    # in flight. The durable follow-up remains available for reconciliation.
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT id FROM recognition_rows")

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM pending_recognition WHERE id='recognition-timeout'"
             )

    send(ctx.db, :release_recognition)
    assert {:ok, :barrier} = DB.transaction(ctx.db, fn _ -> :barrier end)
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT id FROM recognition_rows")
    send(caller, :finish_recognition_request)
    response = Task.await(request)
    assert response.status == 200
    assert JSON.decode!(response.resp_body) == %{"result" => %{"id" => "wi_committed"}}
    assert get_resp_header(response, "retry-after") == []
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT id FROM recognition_rows")

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM pending_recognition WHERE id='recognition-timeout'"
             )
  end

  test "an unconfirmed deadline is not labelled retry safe", ctx do
    opts =
      Router.init(
        db: ctx.db,
        cli_token: "test-token",
        handlers: %{
          "work-item-create" => fn _ -> raise DB.DeadlineExceeded end
        }
      )

    response =
      conn(
        :post,
        "/agent/dispatch",
        JSON.encode!(%{
          verb: "work-item-create",
          asUser: ctx.device.user_id,
          params: %{title: "test"}
        })
      )
      |> put_req_header("authorization", "Bearer test-token")
      |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
      |> Router.call(opts)

    assert response.status == 500
    assert JSON.decode!(response.resp_body)["error"]["code"] == "server_error"
    assert get_resp_header(response, "retry-after") == []
  end

  defp durable_counts(db) do
    for table <-
          ~w(messages assets wakes turns pending_recognition pending_recognition_waits pending_recognition_failures events lifecycle_events),
        into: %{} do
      {:ok, [[count]]} = DB.query(db, "SELECT COUNT(*) FROM #{table}")
      {table, count}
    end
  end

  defp call_handler(ctx, handler) do
    opts =
      Router.init(db: ctx.db, cli_token: "test-token", handlers: %{"work-item-create" => handler})

    conn(
      :post,
      "/agent/dispatch",
      JSON.encode!(%{
        verb: "work-item-create",
        asUser: ctx.device.user_id,
        params: %{title: "test"}
      })
    )
    |> put_req_header("authorization", "Bearer test-token")
    |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
    |> Router.call(opts)
  end

  defp send_post(ctx) do
    conn(
      :post,
      "/agent/dispatch",
      JSON.encode!(%{
        verb: "post",
        asUser: ctx.device.user_id,
        sessionKey: ctx.session.session_key,
        params: %{content: "test", deviceId: "test-device", clientMessageId: "c_retry"}
      })
    )
    |> put_req_header("authorization", "Bearer test-token")
    |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
    |> Router.call(ctx.opts)
  end

  defp assert_retryable(response) do
    assert response.status == 503
    assert get_resp_header(response, "retry-after") == ["1"]

    assert %{"error" => %{"code" => "db_overloaded", "requestId" => request_id}} =
             JSON.decode!(response.resp_body)

    assert get_resp_header(response, "x-tightbeam-request-id") == [request_id]
  end
end
