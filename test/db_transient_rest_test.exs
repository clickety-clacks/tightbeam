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
    {:ok, locker} = Exqlite.Sqlite3.open(ctx.path)
    :ok = Exqlite.Sqlite3.execute(locker, "BEGIN IMMEDIATE")
    on_exit(fn -> Exqlite.Sqlite3.close(locker) end)
    :ok = DB.execute(ctx.db, "PRAGMA busy_timeout=20")

    post = send_post(ctx)
    assert_retryable(post)

    upload_path = Path.join(ctx.tmp, "upload")
    File.write!(upload_path, "test")
    upload = %Plug.Upload{path: upload_path, filename: "test.txt", content_type: "text/plain"}

    response =
      conn(:post, "/upload", %{"file" => upload})
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(ctx.opts)

    assert_retryable(response)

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
      handler = fn _ ->
        if prior_commit? do
          {:ok, _} = DB.transaction(ctx.db, &DB.Txn.q(&1, "INSERT INTO retry_rows VALUES(1)"))
        end

        {:ok, _} =
          DB.transaction_until(
            ctx.db,
            fn txn ->
              DB.Txn.q(txn, "INSERT INTO retry_rows VALUES(2)")
              Process.sleep(65)
            end,
            System.monotonic_time(:millisecond) + 50
          )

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
      end
    end

    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT id FROM retry_rows")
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
