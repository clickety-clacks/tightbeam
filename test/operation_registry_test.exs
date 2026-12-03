defmodule Tightbeam.Wire.OperationRegistryTest do
  # The end-to-end case listens for diagnostics, which are global.
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Diagnostics, RequestContext, Schema}
  alias Tightbeam.Wire.{OperationRegistry, Router}

  # Routes the router declared before they had a name, so a timeout or overload on
  # any of them was logged as http.not_found.
  @named_late [
    {{"GET", "/api/setup-readiness"}, "http.api_setup_readiness.get"},
    {{"GET", "/api/assignments"}, "http.api_assignments.list"},
    {{"GET", "/api/assignments/:assignment_id/attests"}, "http.api_assignments.attests"},
    {{"GET", "/api/attests"}, "http.api_attests.list"},
    {{"GET", "/api/wakes"}, "http.api_wakes.list"},
    {{"GET", "/api/turns"}, "http.api_turns.list"},
    {{"GET", "/api/sessions/:session_key/tool-calls"}, "http.api_sessions.tool_calls"},
    {{"GET", "/api/sessions/:session_key/tool-calls/:tool_call_id"},
     "http.api_sessions.tool_call"},
    {{"GET", "/api/sessions/:session_key/turn-events"}, "http.api_sessions.turn_events"},
    {{"GET", "/api/sessions/:session_key/turn-events/:turn_event_id"},
     "http.api_sessions.turn_event"},
    {{"GET", "/api/sessions/:session_key/record-events"}, "http.api_sessions.record_events"},
    {{"GET", "/api/artifacts"}, "http.api_artifacts.list"},
    {{"GET", "/api/harness-processes"}, "http.api_harness_processes.list"},
    {{"GET", "/api/work-items/:id/trace"}, "http.api_work_items.trace"},
    {{"GET", "/api/execution-map"}, "http.api_execution_map.get"},
    {{"GET", "/api/execution-map/tree"}, "http.api_execution_map.tree"},
    {{"GET", "/api/execution-map/subtrees/:work_item_id"}, "http.api_execution_map.subtree"},
    {{"GET", "/api/execution-map/assignments"}, "http.api_execution_map.assignments"}
  ]

  test "every route the router declares carries a distinct name" do
    operations = Router.http_operations()
    assert OperationRegistry.check(operations) == :ok

    for {route, name} <- @named_late do
      assert {route, name} in operations
    end
  end

  test "a route without a well-formed name does not compile, in either spelling" do
    for route <- [
          ~s|get "/probe" do\n    send_resp(conn, 204, "")\n  end|,
          ~s|get("/probe") do\n    send_resp(conn, 204, "")\n  end|,
          ~s|get("/probe", []) do\n    send_resp(conn, 204, "")\n  end|,
          ~s|post "/probe", operation: "Not A Name" do\n    send_resp(conn, 204, "")\n  end|
        ] do
      assert_raise CompileError, ~r/must name the operation its log lines use/, fn ->
        compile_router(route)
      end
    end
  end

  test "every compiled route must carry a name; only the unconstrained catch-all goes without" do
    body = ~s|send_resp(conn, 204, "")|

    for route <- [
          ~s|match "/probe", via: :get do\n    #{body}\n  end|,
          ~s|match("/probe") do\n    #{body}\n  end|,
          ~s|Plug.Router.match("/probe", via: :get, do: #{body})|,
          ~s|Plug.Router.get("/probe", do: #{body})|,
          ~s|forward "/probe", to: Plug.Logger|,
          ~s|match "/wild/*glob" do\n    #{body}\n  end|,
          ~s|match _, host: "probe." do\n    #{body}\n  end|,
          ~s|match _, via: :get do\n    #{body}\n  end|,
          # A clause that only reads, or copies, the operation key is not registered.
          ~s|match "/peek" do\n    send_resp(conn, 200, inspect(conn.private[:tightbeam_operation]))\n  end|,
          ~s|match "/peek", private: %{tightbeam_operation: "http.probe.peek"} do\n    #{body}\n  end|,
          # A second catch-all is not the one fallback.
          ~s|match _ do\n    #{body}\n  end|
        ] do
      assert_raise CompileError, ~r/routes without an operation name/, fn ->
        compile_router(route)
      end
    end

    # Every probe router ends with the unconstrained catch-all, and compiles.
    router =
      compile_router(
        ~s|get "/ok", operation: "http.probe.ok" do\n    send_resp(conn, 204, "")\n  end|
      )

    assert router.http_operations() == [{{"GET", "/ok"}, "http.probe.ok"}]
  end

  test "no declared route may take the name reserved for unmatched requests" do
    assert_raise CompileError, ~r/http.not_found is reserved/, fn ->
      compile_router(
        ~s|get "/probe", operation: "http.not_found" do\n    send_resp(conn, 204, "")\n  end|
      )
    end
  end

  test "two routes sharing a name do not compile" do
    routes = """
    get "/one", operation: "http.probe.same" do
        send_resp(conn, 204, "")
      end

      get "/two", operation: "http.probe.same" do
        send_resp(conn, 204, "")
      end
    """

    assert_raise CompileError, ~r/duplicate_operation/, fn -> compile_router(routes) end

    assert OperationRegistry.check([
             {{"GET", "/a"}, "http.a"},
             {{"GET", "/a"}, "http.b"},
             {{"GET", "/c"}, "http.b"}
           ]) ==
             {:error, [{:duplicate_operation, "http.b"}, {:duplicate_route, {"GET", "/a"}}]}
  end

  test "a matched route's name travels on the connection; an unmatched request is not found" do
    router =
      compile_router("""
      get("/probe/:id", operation: "http.probe.get") do
          send_resp(conn, 204, "")
        end
      """)

    assert router.http_operations() == [{{"GET", "/probe/:id"}, "http.probe.get"}]

    matched = Plug.Test.conn(:get, "/probe/7") |> router.call(router.init([]))
    assert matched.status == 204
    assert OperationRegistry.http(matched) == "http.probe.get"

    unmatched = Plug.Test.conn(:get, "/elsewhere") |> router.call(router.init([]))
    assert unmatched.status == 404
    assert OperationRegistry.http(unmatched) == "http.not_found"
  end

  test "a database timeout on a route that had no name is reported under its name" do
    start_supervised!({Diagnostics, notify: self()})
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    opts = Router.init(db: db, cli_token: "private_org_token", handlers: %{})

    previous = Application.fetch_env(:tightbeam, :db_call_timeout_ms)
    Application.put_env(:tightbeam, :db_call_timeout_ms, 50)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :db_call_timeout_ms, value)
        :error -> Application.delete_env(:tightbeam, :db_call_timeout_ms)
      end
    end)

    bandit =
      start_supervised!(
        {Bandit, plug: {Router, opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    :sys.suspend(db)
    id = RequestContext.id("req_")

    try do
      {:ok, {{_, status, _}, _headers, _body}} =
        :httpc.request(
          :get,
          {String.to_charlist("http://127.0.0.1:#{port}/api/assignments"),
           [
             {~c"authorization", ~c"Bearer private_http_token"},
             {~c"x-tightbeam-request-id", String.to_charlist(id)}
           ]},
          [timeout: 5_000],
          body_format: :binary
        )

      assert status == 503

      assert_receive {:diagnostic,
                      %{event: "http_response_terminal", request_id: ^id} = terminal},
                     1_000

      assert terminal.operation == "http.api_assignments.list"
    after
      :sys.resume(db)
    end
  end

  defp compile_router(routes) do
    name = "Tightbeam.Wire.OperationRegistryTest.Probe#{System.unique_integer([:positive])}"

    dir = Path.join(System.tmp_dir!(), "operation-registry-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    file = Path.join(dir, "probe_router.ex")

    File.write!(file, """
    defmodule #{name} do
      use Plug.Router
      use Tightbeam.Wire.OperationRegistry

      plug :match
      plug :dispatch

      #{routes}

      match _ do
        send_resp(conn, 404, "")
      end
    end
    """)

    [{module, _bytecode}] = Code.compile_file(file)
    module
  end
end
