defmodule Tightbeam.Wire.SetupRoutesTest do
  # `tightbeam setup` enrolls its local Chat device and seeds Main through these
  # two routes. These cases moved here from the legacy socket's pair and auth
  # tests when setup stopped using the socket.
  use Tightbeam.TestCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Tightbeam.{DB, Devices, Model, Org}
  alias Tightbeam.Wire.Router

  defmodule MainSeedRaceDB do
    use GenServer

    def start_link({name, db}), do: GenServer.start_link(__MODULE__, db, name: name)
    def init(db), do: {:ok, %{db: db, waiting: nil, armed: true}}

    def handle_call({:query, sql, _params} = request, from, state) do
      if state.armed and String.contains?(sql, "FROM sessions") and
           String.contains?(sql, "WHERE sessionKey = ?1") do
        result = GenServer.call(state.db, request)

        case state.waiting do
          nil ->
            {:noreply, %{state | waiting: {from, result}}}

          {first_from, first_result} ->
            GenServer.reply(first_from, first_result)
            {:reply, result, %{state | waiting: nil, armed: false}}
        end
      else
        {:reply, GenServer.call(state.db, request), state}
      end
    end

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request), state}
  end

  defmodule MainSeedFailureDB do
    use GenServer

    def start_link({name, db, error}),
      do: GenServer.start_link(__MODULE__, {db, error}, name: name)

    def init(state), do: {:ok, state}

    def handle_call({:db_call, _envelope, {:transaction, _fun}}, _from, {db, error}) do
      {:reply, {:error, error}, {db, error}}
    end

    def handle_call({:db_call, envelope, request}, _from, {db, error}) do
      {:reply, GenServer.call(db, {:db_call, envelope, request}), {db, error}}
    end

    def handle_call({:transaction, _fun}, _from, {db, error}) do
      {:reply, {:error, error}, {db, error}}
    end

    def handle_call(request, _from, {db, error}) do
      {:reply, GenServer.call(db, request), {db, error}}
    end
  end

  setup do
    db = :"setup_routes_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)

    deps = %{
      db: db,
      handlers: %{},
      defaults: %{
        archetype: "default",
        host: "testhost",
        harness: :claude,
        provider: fn -> :anthropic end,
        model: Model.new("fable")
      }
    }

    %{db: db, deps: deps}
  end

  defp enroll(deps, body) do
    conn(:post, "/api/setup/device", JSON.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> Router.call(Router.init(deps))
  end

  defp seed_main(deps, token) do
    conn(:post, "/api/setup/main-session", "{}")
    |> put_req_header("authorization", "Bearer " <> token)
    |> Router.call(Router.init(deps))
  end

  defp error_code(response), do: JSON.decode!(response.resp_body)["error"]["code"]

  test "the first device becomes the admin's; later devices wait; denied devices stay out", ctx do
    first = enroll(ctx.deps, %{"deviceId" => "d1", "claimedName" => "Carla"})
    assert first.status == 200, first.resp_body
    assert %{"token" => "tbt_" <> _ = token, "userId" => "carla"} = JSON.decode!(first.resp_body)
    assert %{user_id: "carla", is_admin: true} = Devices.by_token(ctx.db, token)

    # A known allowlisted device gets a fresh token; the old one stops working.
    again = enroll(ctx.deps, %{"deviceId" => "d1", "claimedName" => "Carla"})
    assert again.status == 200, again.resp_body
    assert %{"token" => rotated, "userId" => "carla"} = JSON.decode!(again.resp_body)
    assert rotated != token
    assert Devices.by_token(ctx.db, token) == nil

    second = enroll(ctx.deps, %{"deviceId" => "d2", "claimedName" => "Guest"})
    assert second.status == 403
    assert error_code(second) == "pair_pending"
    assert %{status: "pending", token: nil} = Devices.by_id(ctx.db, "d2")

    Devices.deny(ctx.db, "d2")
    denied = enroll(ctx.deps, %{"deviceId" => "d2", "claimedName" => "Guest"})
    assert denied.status == 403
    assert error_code(denied) == "pair_denied"
  end

  test "seeding Main requires an allowlisted device token", ctx do
    first = enroll(ctx.deps, %{"deviceId" => "d1", "claimedName" => "Carla"})
    %{"token" => token, "userId" => user_id} = JSON.decode!(first.resp_body)

    Devices.revoke(ctx.db, "d1")
    revoked = seed_main(ctx.deps, token)
    assert revoked.status == 401
    assert error_code(revoked) == "auth_failed"

    unknown = seed_main(ctx.deps, "nope")
    assert unknown.status == 401
    assert error_code(unknown) == "auth_failed"

    assert Org.list_for_user(ctx.db, user_id, false) == []
  end

  test "the first device seeds Main and a repeat leaves it as it is", ctx do
    first = enroll(ctx.deps, %{"deviceId" => "d1", "claimedName" => "Carla"})
    %{"token" => token, "userId" => user_id} = JSON.decode!(first.resp_body)
    key = Org.personal_session_key(user_id)

    seeded = seed_main(ctx.deps, token)
    assert seeded.status == 200, seeded.resp_body
    assert JSON.decode!(seeded.resp_body) == %{"sessionKey" => key}

    assert %{
             kind: "main",
             display_name: "Main",
             owner_user_id: ^user_id,
             archetype: "default",
             harness: "claude",
             provider: "anthropic"
           } = Org.get(ctx.db, key)

    repeat = seed_main(ctx.deps, token)
    assert repeat.status == 200, repeat.resp_body
    assert [%{session_key: ^key}] = Org.list_for_user(ctx.db, user_id, false)
  end

  test "concurrent first seeds converge on one personal main stream", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{device_id: "race", claimed_name: "Carla", platform: nil, model: nil})

    proxy = :"main_seed_race_db_#{System.unique_integer([:positive])}"
    start_supervised!({MainSeedRaceDB, {proxy, ctx.db}})
    deps = %{ctx.deps | db: proxy}
    parent = self()

    refs =
      for _ <- 1..2 do
        spawn_monitor(fn -> send(parent, {:seeded, seed_main(deps, device.token).status}) end)
        |> elem(1)
      end

    for _ <- refs do
      assert_receive {:seeded, 200}
    end

    for ref <- refs do
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
    end

    assert [%{session_key: key}] = Org.list_for_user(ctx.db, device.user_id, false)
    assert key == Org.personal_session_key(device.user_id)
  end

  test "personal Main chooses a free global label without changing stable keys", ctx do
    {:paired, first} =
      Devices.pair(ctx.db, %{
        device_id: "main-first",
        claimed_name: "First",
        platform: nil,
        model: nil
      })

    assert seed_main(ctx.deps, first.token).status == 200

    first_key = Org.personal_session_key(first.user_id)
    first_main = Org.get(ctx.db, first_key)
    assert first_main.display_name == "Main"

    Org.create(ctx.db, %{
      session_key: "reserved-main-two",
      display_name: " main (2) ",
      kind: "custom",
      owner_user_id: first.user_id,
      origin: "user:#{first.user_id}",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    {:pending, pending} =
      Devices.pair(ctx.db, %{
        device_id: "main-second",
        claimed_name: "Second",
        platform: nil,
        model: nil
      })

    second = Devices.approve(ctx.db, pending.device_id)
    assert seed_main(ctx.deps, second.token).status == 200

    second_key = Org.personal_session_key(second.user_id)
    second_main = Org.get(ctx.db, second_key)
    assert second_key != first_key
    assert second_main.display_name == "Main (3)"
    assert second_main.owner_user_id == second.user_id
    assert Org.get(ctx.db, first_key).display_name == "Main"
    assert Org.get(ctx.db, first_key).owner_user_id == first.user_id
    assert Org.get(ctx.db, "Main (3)") == nil
  end

  test "personal Main allocation failure is refused without creating a session", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "main-failure",
        claimed_name: "Failure",
        platform: nil,
        model: nil
      })

    error = %Tightbeam.Org.DisplayNameError{
      code: "display_name_taken",
      message: "display name is already in use"
    }

    proxy = :main_seed_failure_db
    start_supervised!({MainSeedFailureDB, {proxy, ctx.db, error}})
    response = seed_main(%{ctx.deps | db: proxy}, device.token)

    assert response.status == 409

    assert JSON.decode!(response.resp_body) == %{
             "error" => %{
               "code" => "display_name_taken",
               "message" => "display name is already in use"
             }
           }

    assert Org.get(ctx.db, Org.personal_session_key(device.user_id)) == nil
  end

  test "an unresolved Main creation failure is logged by class and refused", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "main-create-failure",
        claimed_name: "Failure",
        platform: nil,
        model: nil
      })

    for {error, class} <- [
          {%Tightbeam.DB.Error{message: "database refused secret-marker"}, "Tightbeam.DB.Error"},
          {%RuntimeError{message: "callback failed secret-marker"}, "RuntimeError"},
          {:secret_marker_reason, "other"},
          {%{__struct__: :secret_marker_module, __exception__: true, message: "forged"}, "other"}
        ] do
      proxy = :"main_seed_create_failure_#{System.unique_integer([:positive])}"
      start_supervised!({MainSeedFailureDB, {proxy, ctx.db, error}}, id: proxy)

      {response, log} =
        ExUnit.CaptureLog.with_log(fn -> seed_main(%{ctx.deps | db: proxy}, device.token) end)

      assert response.status == 500

      assert JSON.decode!(response.resp_body)["error"] == %{
               "code" => "server_error",
               "message" => "could not initialize the personal session"
             }

      assert log =~ "personal session seed failed phase=create cause=#{class}"
      refute log =~ "secret-marker"
      assert Org.get(ctx.db, Org.personal_session_key(device.user_id)) == nil
    end
  end

  test "fresh Main refuses an invalid provider pair and accepts an exact registered pair", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "main-pair",
        claimed_name: "Fixture",
        platform: nil,
        model: nil
      })

    key = Org.personal_session_key(device.user_id)

    for provider <- ["openai", "unknown-provider"] do
      defaults = %{harness: :fixture, model: Model.new("fixture-model"), provider: provider}

      {response, log} =
        ExUnit.CaptureLog.with_log(fn ->
          seed_main(%{ctx.deps | defaults: defaults}, device.token)
        end)

      assert response.status == 500
      assert error_code(response) == "server_error"
      assert log =~ "personal session seed failed phase=route cause=invalid_provider"
      assert Org.get(ctx.db, key) == nil
    end

    defaults = %{harness: :fixture, model: Model.new("fixture-model")}
    assert seed_main(%{ctx.deps | defaults: defaults}, device.token).status == 200
    assert %{harness: "fixture", provider: "fixture_provider"} = Org.get(ctx.db, key)
  end

  test "fresh Pi Main requires a configured route during a catalog gap", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "pi-main",
        claimed_name: "Fixture",
        platform: nil,
        model: nil
      })

    key = Org.personal_session_key(device.user_id)
    base_dir = Path.join(System.tmp_dir!(), "pi-main-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(base_dir) end)

    path = Tightbeam.LocalOpenAi.Providers.provider_path(base_dir, "spark")
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      ~s({"name":"spark","type":"local-openai","endpoint":"https://example.invalid/v1"})
    )

    for family <- ["missing/model", "Invalid/model", "spark/", "spark/ "] do
      defaults = %{harness: :pi, model: Model.new(family), base_dir: base_dir}
      response = seed_main(%{ctx.deps | defaults: defaults}, device.token)
      assert response.status == 500
      assert error_code(response) == "server_error"
      assert Org.get(ctx.db, key) == nil
    end

    model = Model.new("spark/model")
    defaults = %{harness: :pi, model: model, base_dir: base_dir}
    assert seed_main(%{ctx.deps | defaults: defaults}, device.token).status == 200
    assert %{harness: "pi", provider: "local_openai", model: ^model} = Org.get(ctx.db, key)

    assert {:ok, %{provider: "opencode_go", credential_names: []}} =
             Tightbeam.Harness.Route.from_defaults(
               %{defaults | model: Model.new("unqualified-default")},
               Tightbeam.Placement.local_host_name()
             )
  end
end
