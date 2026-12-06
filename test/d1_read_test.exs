defmodule Tightbeam.D1ReadTest do
  # Not async: Tightbeam.TestCase registers Tightbeam.RailEpisodes and
  # Tightbeam.TurnObservations under their module names in every test's setup,
  # so two concurrent tests under this template race for one global name.
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{D1Read, DB, Devices, Harness, Org, Placement, Schema}

  setup do
    db = :"d1_read_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Schema.ensure_all(db)
    %{db: db}
  end

  @tag d1_delta: true
  test "the seam serializes config and host environment with values redacted", %{db: db} do
    :ok = Org.put_setting(db, "default-archetype", "default")
    :ok = Org.put_setting(db, "private-priority", "secret")

    assert [default, private] = D1Read.collection(db, "/unused", :config, %{})
    assert default["value"] == "default"
    assert private["value"] == nil

    assert {:ok, activation_rows} =
             DB.query(
               db,
               "SELECT key FROM org_settings WHERE key GLOB 'record-event-feed-activation:*' ORDER BY key"
             )

    assert Enum.map(activation_rows, &hd/1) == [
             "record-event-feed-activation:assignment.opened",
             "record-event-feed-activation:work_item.filed"
           ]

    assert D1Read.detail(db, "/unused", :config, "record-event-feed-activation:work_item.filed") ==
             nil

    assert D1Read.encode(:config, private) ==
             ~s({"key":"private-priority","value":null,"updatedAt":#{private["updatedAt"]},"rowVersion":#{private["rowVersion"]}})

    assert {:ok, _host} =
             Placement.register_host(db, "alpha", %{
               ssh: "operator@alpha",
               base_dir: "/private/alpha",
               cli_bin: "/private/tightbeam",
               adapter_bin_dir: "/private/adapters"
             })

    harness = hd(Harness.all()).wire_name()

    assert %{changed: true} =
             Placement.set_env_overlay_with_firehose(
               db,
               "alpha",
               harness,
               "PRIVATE_TOKEN",
               "secret",
               "user:admin",
               %{
                 verb: "host-env-set",
                 origin: "user:admin",
                 principal: {:user, "admin"},
                 params: %{}
               }
             )

    assert [environment] = D1Read.collection(db, "/unused", :host_environment, %{})
    assert environment["value"] == nil
    assert environment["valuePresent"] == true
    refute D1Read.encode(:host_environment, environment) =~ "secret"
  end

  test "config visibility excludes only the exact activation prefix", %{db: db} do
    key = "Record-event-feed-activation:ordinary-setting"
    :ok = Org.put_setting(db, key, "ordinary")

    assert [item] = D1Read.collection(db, "/unused", :config, %{"key" => [key]})
    assert item["key"] == key
    assert item["value"] == nil
    assert D1Read.detail(db, "/unused", :config, key) == item
  end

  test "the seam reads current users in stable public tuple order", %{db: db} do
    Devices.add_user(db, "zeta", false)
    Devices.add_user(db, "alpha", true)

    users = D1Read.collection(db, "/unused", :users, %{})

    assert Enum.map(users, & &1["userId"]) == ["alpha", "zeta"]
    assert Enum.all?(users, &(is_boolean(&1["isAdmin"]) and is_integer(&1["rowVersion"])))
  end

  test "database collection pages return the requested items and page directions", %{db: db} do
    for index <- 1..80 do
      :ok =
        Org.put_setting(db, "page-setting-#{String.pad_leading(to_string(index), 3, "0")}", "x")
    end

    page = D1Read.page(db, "/unused", :config, %{}, :latest, 5)

    assert length(page.items) == 5

    assert Enum.map(page.items, & &1["key"]) ==
             Enum.map(76..80, fn index ->
               "page-setting-" <> String.pad_leading(to_string(index), 3, "0")
             end)

    assert page.flags.has_more_before == true
    assert page.flags.has_more_after == false

    before_activation =
      D1Read.page(
        db,
        "/unused",
        :config,
        %{},
        {:before, ["record-event-feed-activation:work_item.filed"]},
        5
      )

    assert Enum.map(before_activation.items, & &1["key"]) ==
             Enum.map(76..80, fn index ->
               "page-setting-#{String.pad_leading(to_string(index), 3, "0")}"
             end)

    assert before_activation.flags.has_more_before == true
    assert before_activation.flags.has_more_after == false

    after_visible =
      D1Read.page(db, "/unused", :config, %{}, {:after, ["page-setting-080"]}, 5)

    assert after_visible.items == []
    assert after_visible.flags.has_more_before == true
    assert after_visible.flags.has_more_after == false

    exact_keys =
      Enum.map(1..5, fn index ->
        "page-setting-#{String.pad_leading(to_string(index), 3, "0")}"
      end)

    exact = D1Read.page(db, "/unused", :config, %{"key" => exact_keys}, :earliest, 5)
    assert length(exact.items) == 5
    assert Enum.map(exact.items, & &1["key"]) == exact_keys
    assert exact.flags.has_more_before == false
    assert exact.flags.has_more_after == false

    empty = D1Read.page(db, "/unused", :config, %{"key" => ["absent-setting"]}, :latest, 5)
    assert empty.items == []
    assert empty.flags.has_more_before == false
    assert empty.flags.has_more_after == false
  end
end

defmodule Tightbeam.D1ReadRouteTest do
  use Tightbeam.TestCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Tightbeam.{D1Read, DB, Devices, Harness, Identity, Org, Placement, Schema}
  alias Tightbeam.StateResources
  alias Tightbeam.Wire.Router

  setup do
    base_dir =
      Path.join(System.tmp_dir!(), "tightbeam-d1-route-#{System.unique_integer([:positive])}")

    :initialized = Identity.init!(base_dir)

    db = :"d1_route_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Schema.ensure_all(db)

    {:paired, admin} =
      Devices.pair(db, %{device_id: "d1-admin", claimed_name: "admin", platform: nil, model: nil})

    {:pending, _} =
      Devices.pair(db, %{
        device_id: "d1-operator",
        claimed_name: "operator",
        platform: nil,
        model: nil
      })

    operator = Devices.approve(db, "d1-operator", "operator")
    session = ensure_main_session(db, "admin")

    for user <- ~w(alpha beta zeta) do
      Devices.add_user(db, user, false)
    end

    for host <- ~w(alpha beta zeta) do
      assert {:ok, _host} =
               Placement.register_host(db, host, %{
                 ssh: "operator@#{host}",
                 base_dir: "/tmp/#{host}",
                 cli_bin: "/tmp/tightbeam",
                 adapter_bin_dir: "/tmp/adapters"
               })
    end

    :ok = Org.put_setting(db, "default-archetype", "default")

    harness = hd(Harness.all()).wire_name()

    assert {:ok, _overlay} =
             Placement.set_env_overlay(
               db,
               "alpha",
               harness,
               "D1_TEST_VALUE",
               "redacted",
               "user:admin"
             )

    opts =
      Router.init(
        db: db,
        base_dir: base_dir,
        handlers: %{},
        cli_token: "tbc_d1_route",
        session_status: fn _ -> nil end
      )

    on_exit(fn -> File.rm_rf!(base_dir) end)

    %{db: db, base_dir: base_dir, opts: opts, admin: admin, operator: operator, session: session}
  end

  @tag :kungfu_protection
  test "available D1 routes retain fixed envelopes", ctx do
    for {path, resource, resource_key} <- [
          {"/api/config", "config", :config},
          {"/api/host-env", "host environment", :host_environment},
          {"/api/hosts", "hosts", :hosts},
          {"/api/users", "users", :users},
          {"/api/identity", "identity", :identity}
        ] do
      response = get(ctx.opts, path, ctx.admin.token)
      assert response.status == 200, "#{path}: #{response.resp_body}"
      assert get_resp_header(response, "cache-control") == ["no-store"]
      assert JSON.decode!(response.resp_body)["resource"] == resource
      assert JSON.decode!(response.resp_body)["schemaVersion"] == 1

      for item <- D1Read.collection(ctx.db, ctx.base_dir, resource_key, %{}) do
        assert response.resp_body =~ D1Read.encode(resource_key, item)
      end
    end

    users = get(ctx.opts, "/api/users?userId=alpha&userId=beta&userId=zeta", ctx.admin.token)

    assert JSON.decode!(users.resp_body)["items"] |> Enum.map(& &1["userId"]) ==
             ~w(alpha beta zeta)

    assert get(ctx.opts, "/api/config/default-archetype", ctx.admin.token).status == 200
    assert get(ctx.opts, "/api/hosts/alpha", ctx.admin.token).status == 200
    assert get(ctx.opts, "/api/users/alpha", ctx.admin.token).status == 200
  end

  test "users and session host cursors replay in both directions with fixed tuple bytes",
       ctx do
    users_path = "/api/users?userId=alpha&userId=beta&userId=zeta&limit=1"
    first = get(ctx.opts, users_path, ctx.admin.token)
    first_page = JSON.decode!(first.resp_body)
    assert Enum.map(first_page["items"], & &1["userId"]) == ["zeta"]

    users_payload = decode_cursor(first_page["page"]["oldestCursor"])

    assert Enum.sort(Map.keys(users_payload)) ==
             Enum.sort(
               ~w(direction filters principalId principalKind resource route tuple version)
             )

    assert users_payload["tuple"] == ["zeta"]

    assert first_page["page"]["oldestCursor"] ==
             users_payload
             |> JSON.encode!()
             |> Base.url_encode64(padding: false)

    previous =
      get(
        ctx.opts,
        users_path <> "&before=" <> first_page["page"]["oldestCursor"],
        ctx.admin.token
      )

    previous_page = JSON.decode!(previous.resp_body)
    assert Enum.map(previous_page["items"], & &1["userId"]) == ["beta"]

    forward =
      get(
        ctx.opts,
        users_path <> "&after=" <> previous_page["page"]["newestCursor"],
        ctx.admin.token
      )

    assert Enum.map(JSON.decode!(forward.resp_body)["items"], & &1["userId"]) == ["zeta"]

    stale_principal =
      get(
        ctx.opts,
        users_path <> "&after=" <> first_page["page"]["newestCursor"],
        ctx.operator.token
      )

    assert stale_principal.status == 404
    assert JSON.decode!(stale_principal.resp_body)["error"]["code"] == "not_found"

    malformed = get(ctx.opts, users_path <> "&after=not-a-cursor", ctx.admin.token)
    assert malformed.status == 400
    assert JSON.decode!(malformed.resp_body)["error"]["code"] == "invalid_cursor"

    newest_cursor = first_page["page"]["newestCursor"]
    assert get(ctx.opts, users_path <> "&after=" <> newest_cursor, ctx.admin.token).status == 200

    stale_version =
      newest_cursor
      |> decode_cursor()
      |> Map.put("version", 0)
      |> JSON.encode!()
      |> Base.url_encode64(padding: false)

    stale = get(ctx.opts, users_path <> "&after=" <> stale_version, ctx.admin.token)
    assert stale.status == 400
    assert JSON.decode!(stale.resp_body)["error"]["code"] == "invalid_cursor"

    hosts_path = "/api/hosts?host=alpha&host=beta&host=zeta&limit=1"
    hosts = get(ctx.opts, hosts_path, ctx.session.cli_token) |> then(&JSON.decode!(&1.resp_body))
    assert Enum.map(hosts["items"], & &1["host"]) == ["zeta"]

    hosts_before =
      get(
        ctx.opts,
        hosts_path <> "&before=" <> hosts["page"]["oldestCursor"],
        ctx.session.cli_token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(hosts_before["items"], & &1["host"]) == ["beta"]

    hosts_after =
      get(
        ctx.opts,
        hosts_path <> "&after=" <> hosts_before["page"]["newestCursor"],
        ctx.session.cli_token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(hosts_after["items"], & &1["host"]) == ["zeta"]
  end

  test "config and host-environment collections page through filtered composite keys", ctx do
    :ok = Org.put_setting(ctx.db, "rest-page-a", "a")
    :ok = Org.put_setting(ctx.db, "rest-page-b", "b")

    config_path = "/api/config?key=rest-page-a&key=rest-page-b&limit=1"

    newest_config =
      get(ctx.opts, config_path, ctx.admin.token)
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(newest_config["items"], & &1["key"]) == ["rest-page-b"]
    assert newest_config["page"]["hasMoreBefore"] == true

    explicit_tail =
      get(ctx.opts, config_path <> "&tail=true", ctx.admin.token)
      |> then(&JSON.decode!(&1.resp_body))

    explicit_head =
      get(ctx.opts, config_path <> "&tail=false", ctx.admin.token)
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(explicit_tail["items"], & &1["key"]) == ["rest-page-b"]
    assert Enum.map(explicit_head["items"], & &1["key"]) == ["rest-page-a"]
    assert explicit_head["page"]["hasMoreBefore"] == false
    assert explicit_head["page"]["hasMoreAfter"] == true

    older_config =
      get(
        ctx.opts,
        config_path <> "&before=" <> newest_config["page"]["oldestCursor"],
        ctx.admin.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(older_config["items"], & &1["key"]) == ["rest-page-a"]
    assert older_config["page"]["hasMoreBefore"] == false
    assert older_config["page"]["hasMoreAfter"] == true

    harness = hd(Harness.all()).wire_name()

    for name <- ~w(REST_PAGE_A REST_PAGE_B) do
      assert %{changed: true} =
               Placement.set_env_overlay_with_firehose(
                 ctx.db,
                 "alpha",
                 harness,
                 name,
                 "secret",
                 "user:admin",
                 %{
                   verb: "host-env-set",
                   origin: "user:admin",
                   principal: {:user, "admin"},
                   params: %{}
                 }
               )
    end

    environment_path =
      "/api/host-env?host=alpha&harness=#{URI.encode_www_form(harness)}" <>
        "&name=REST_PAGE_A&name=REST_PAGE_B&limit=1"

    newest_environment =
      get(ctx.opts, environment_path, ctx.admin.token)
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(newest_environment["items"], & &1["name"]) == ["REST_PAGE_B"]
    assert newest_environment["page"]["hasMoreBefore"] == true
    assert is_nil(hd(newest_environment["items"])["value"])

    older_environment =
      get(
        ctx.opts,
        environment_path <> "&before=" <> newest_environment["page"]["oldestCursor"],
        ctx.admin.token
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(older_environment["items"], & &1["name"]) == ["REST_PAGE_A"]

    for path <- ["/api/identity?limit=1", "/api/kungfu?limit=1"] do
      response = get(ctx.opts, path, ctx.admin.token)
      assert response.status == 200, "#{path}: #{response.resp_body}"
      assert length(JSON.decode!(response.resp_body)["items"]) <= 1
      assert JSON.decode!(response.resp_body)["page"]["hasMoreBefore"] in [false, true]
      assert JSON.decode!(response.resp_body)["page"]["hasMoreAfter"] in [false, true]
    end

    identity =
      get(ctx.opts, "/api/identity?limit=1", ctx.admin.token)
      |> then(&JSON.decode!(&1.resp_body))

    for direction <- ["before", "after"] do
      cursor =
        identity["page"][if(direction == "before", do: "oldestCursor", else: "newestCursor")]

      empty =
        get(ctx.opts, "/api/identity?limit=1&#{direction}=" <> cursor, ctx.admin.token)
        |> then(&JSON.decode!(&1.resp_body))

      assert empty["items"] == []
      assert empty["page"]["hasMoreBefore"] == false
      assert empty["page"]["hasMoreAfter"] == false
    end

    for {sql, params} <- [
          {"SELECT key FROM org_settings WHERE key > ? ORDER BY key LIMIT ?", ["A", 6]},
          {
            "SELECT host, harness, name FROM host_environment_projection " <>
              "WHERE host = ? AND (harness > ? OR (harness = ? AND name > ?)) " <>
              "ORDER BY host, harness, name LIMIT ?",
            ["alpha", "claude", "claude", "A", 6]
          },
          {"SELECT name FROM hosts WHERE name > ? ORDER BY name LIMIT ?", ["A", 6]},
          {"SELECT userId FROM users WHERE userId > ? ORDER BY userId LIMIT ?", ["A", 6]}
        ] do
      {:ok, plan} = DB.query(ctx.db, "EXPLAIN QUERY PLAN " <> sql, params)
      refute inspect(plan) =~ "USE TEMP B-TREE"
    end
  end

  test "config routes hide activation metadata without hiding unrelated settings", ctx do
    case_variant_key = "Record-event-feed-activation:ordinary-setting"
    :ok = Org.put_setting(ctx.db, case_variant_key, "ordinary")

    newest_config =
      get(ctx.opts, "/api/config?limit=1", ctx.admin.token)
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(newest_config["items"], & &1["key"]) == ["default-archetype"]
    assert newest_config["page"]["hasMoreBefore"] == true
    assert newest_config["page"]["hasMoreAfter"] == false

    hidden_detail =
      get(ctx.opts, "/api/config/record-event-feed-activation:work_item.filed", ctx.admin.token)

    assert hidden_detail.status == 404

    visible_detail = get(ctx.opts, "/api/config/" <> case_variant_key, ctx.admin.token)
    assert visible_detail.status == 200
    assert JSON.decode!(visible_detail.resp_body)["item"]["key"] == case_variant_key
  end

  @tag rest_r7_encoder: true
  test "all shared collections accept an implicit org read principal", ctx do
    for {path, resource} <- [
          {"/api/config", "config"},
          {"/api/host-env", "host environment"},
          {"/api/hosts", "hosts"},
          {"/api/users", "users"},
          {"/api/identity", "identity"},
          {"/api/kungfu", "kungfu"}
        ] do
      default = get(ctx.opts, path, "tbc_d1_route")
      assert default.status == 200
      assert JSON.decode!(default.resp_body)["resource"] == resource

      for {query, code} <- [
            {"?unknown=value", "invalid_filter"},
            {"?asUser=", "invalid_message"},
            {"?asUser=admin&asUser=admin", "invalid_as_user"}
          ] do
        response = get(ctx.opts, path <> query, "tbc_d1_route")
        assert response.status == 400

        assert JSON.decode!(response.resp_body) ==
                 %{"schemaVersion" => 1, "resource" => resource, "error" => %{"code" => code}}

        assert get_resp_header(response, "cache-control") == ["no-store"]
      end

      invalid = get(ctx.opts, path <> "?asUser=admin&asUser=admin", "invalid-token")
      assert invalid.status == 401
      assert JSON.decode!(invalid.resp_body)["error"]["code"] == "auth_failed"
    end
  end

  test "D1 preserves auth, visibility, error bytes, and cache", ctx do
    assert get(ctx.opts, "/api/config?asUser=admin", "tbc_d1_route").status == 200
    assert get(ctx.opts, "/api/hosts?host=alpha", ctx.session.cli_token).status == 200
    assert get(ctx.opts, "/api/hosts", "bad-token").status == 401

    invalid = get(ctx.opts, "/api/config?unknown=value", ctx.admin.token)
    assert invalid.status == 400
    assert JSON.decode!(invalid.resp_body)["error"]["code"] == "invalid_filter"

    shared = get(ctx.opts, "/api/config/default-archetype", ctx.operator.token)
    missing = get(ctx.opts, "/api/config/missing", ctx.admin.token)

    assert shared.status == 200

    assert shared.resp_body ==
             get(ctx.opts, "/api/config/default-archetype", ctx.admin.token).resp_body

    assert missing.status == 404
    assert get_resp_header(shared, "cache-control") == ["no-store"]
    assert get_resp_header(missing, "cache-control") == ["no-store"]
  end

  test "decision-request collection filters and pages by raisedAt and id", ctx do
    for {id, raised_at} <- [
          {"dr_page_1", 10},
          {"dr_page_2", 20},
          {"dr_page_tie_a", 20},
          {"dr_page_tie_z", 20},
          {"dr_page_3", 30}
        ] do
      {:ok, _rows} =
        DB.query(
          ctx.db,
          """
          INSERT INTO decision_requests
            (id, kind, raiserId, ownerUserId, raisedAt, deadlineAt, statuteName,
             actionKey, question, context, status)
          VALUES (?1, 'statute', 'user:admin', 'admin', ?2, ?3, ?4,
                  'read', 'Allow the read?', '{}', 'open')
          """,
          [id, raised_at, raised_at + 60_000, id]
        )
    end

    first = get(ctx.opts, "/api/decision-requests?kind=statute&limit=2", ctx.admin.token)

    assert first.status == 200
    assert get_resp_header(first, "cache-control") == ["no-store"]
    decoded = JSON.decode!(first.resp_body)
    assert decoded["resource"] == "decision requests"
    assert Enum.map(decoded["items"], & &1["id"]) == ["dr_page_tie_z", "dr_page_3"]
    assert decoded["page"]["hasMoreBefore"]
    refute decoded["page"]["hasMoreAfter"]

    encoded_items =
      Enum.map_join(decoded["items"], ",", fn item ->
        StateResources.encode_item("decision requests", item, %{})
      end)

    assert first.resp_body =~ "\"items\":[#{encoded_items}],\"page\":"

    older_cursor = decoded["page"]["oldestCursor"]
    older_path = "/api/decision-requests?kind=statute&limit=2&before=#{older_cursor}"
    older = get(ctx.opts, older_path, ctx.admin.token)

    assert Enum.map(JSON.decode!(older.resp_body)["items"], & &1["id"]) == [
             "dr_page_2",
             "dr_page_tie_a"
           ]

    oldest_cursor = JSON.decode!(older.resp_body)["page"]["oldestCursor"]
    oldest_path = "/api/decision-requests?kind=statute&limit=2&before=#{oldest_cursor}"
    oldest = get(ctx.opts, oldest_path, ctx.admin.token)
    assert Enum.map(JSON.decode!(oldest.resp_body)["items"], & &1["id"]) == ["dr_page_1"]
    assert get(ctx.opts, "/api/decision-requests?status=unknown", ctx.admin.token).status == 400

    for {id, owner_user_id, raised_at} <- [
          {"dr_hidden_1", "admin", 100},
          {"dr_hidden_2", "admin", 200},
          {"dr_owner_visible", "operator", 40}
        ] do
      {:ok, _rows} =
        DB.query(
          ctx.db,
          """
          INSERT INTO decision_requests
            (id, kind, raiserId, ownerUserId, raisedAt, deadlineAt, statuteName,
             actionKey, question, context, status)
          VALUES (?1, 'statute', 'user:admin', ?2, ?3, ?4, ?5,
                  'read', 'Allow the read?', '{}', 'open')
          """,
          [id, owner_user_id, raised_at, raised_at + 60_000, id]
        )
    end

    owner_page =
      get(ctx.opts, "/api/decision-requests?kind=statute&limit=1", ctx.operator.token)

    assert Enum.map(JSON.decode!(owner_page.resp_body)["items"], & &1["id"]) == [
             "dr_owner_visible"
           ]
  end

  test "session asUser preserves the authenticated session view", ctx do
    ordinary = get(ctx.opts, "/api/hosts", ctx.session.cli_token)
    assert ordinary.status == 200

    for query <- ["?asUser=admin", "?asUser=", "?asUser=operator"] do
      response = get(ctx.opts, "/api/hosts" <> query, ctx.session.cli_token)
      assert response.status == 200

      assert JSON.decode!(response.resp_body)["items"] ==
               JSON.decode!(ordinary.resp_body)["items"]
    end
  end

  test "missing REST details retain the not-found response", ctx do
    response = get(ctx.opts, "/api/assignments/missing", ctx.admin.token)

    assert response.status == 404

    assert JSON.decode!(response.resp_body) == %{
             "schemaVersion" => 1,
             "resource" => "assignments",
             "error" => %{"code" => "not_found"}
           }
  end

  @tag :kungfu_protection
  test "kungfu collection and detail serve unchanged listed bytes with exact hashes", ctx do
    first = get(ctx.opts, "/api/kungfu", ctx.admin.token)
    assert first.status == 200
    assert get_resp_header(first, "cache-control") == ["no-store"]
    items = JSON.decode!(first.resp_body)["items"]
    assert items != []

    for item <- items do
      expected = Identity.public_kungfu(ctx.base_dir, item["name"])
      assert item["documents"] == expected["documents"]

      for doc <- item["documents"] do
        assert doc["path"] in ~w(README.md capabilities.md preferred-models.md)

        assert doc["sha256"] ==
                 :crypto.hash(:sha256, doc["content"]) |> Base.encode16(case: :lower)
      end

      detail = get(ctx.opts, "/api/kungfu/" <> item["name"], ctx.admin.token)
      assert detail.status == 200
      assert detail.resp_body =~ D1Read.encode(:kungfu, item)
    end

    assert get(ctx.opts, "/api/kungfu", ctx.admin.token).resp_body == first.resp_body
    assert get(ctx.opts, "/api/kungfu/no-such-bundle", ctx.admin.token).status == 404
  end

  @tag :kungfu_protection
  test "kungfu serving preserves prior auth principal visibility and query decisions", ctx do
    assert get(ctx.opts, "/api/kungfu", "invalid").status == 401
    assert get(ctx.opts, "/api/kungfu", "tbc_d1_route").status == 200
    invalid = get(ctx.opts, "/api/kungfu?unknown=value", ctx.admin.token)
    assert invalid.status == 400
    assert JSON.decode!(invalid.resp_body)["error"]["code"] == "invalid_filter"
    session_read = get(ctx.opts, "/api/kungfu", ctx.session.cli_token)
    selected_read = get(ctx.opts, "/api/kungfu?asUser=other", ctx.session.cli_token)
    assert selected_read.status == 200
    assert selected_read.resp_body == session_read.resp_body
    hidden = get(ctx.opts, "/api/kungfu/no-such-bundle", ctx.operator.token)
    assert hidden.status == 404
    collection = get(ctx.opts, "/api/kungfu", ctx.operator.token)
    assert collection.status == 200

    admin_collection = get(ctx.opts, "/api/kungfu", ctx.admin.token)

    assert JSON.decode!(collection.resp_body)["items"] ==
             JSON.decode!(admin_collection.resp_body)["items"]

    assert get(ctx.opts, "/api/hosts", ctx.admin.token).status == 200
  end

  @tag d1_delta: true
  test "authenticated host REST notice and rebuild agree without widening host environment",
       ctx do
    alias Tightbeam.{StateResources, StateVisibility}
    alias Tightbeam.Firehose.{Hub, Rebuild}
    start_supervised!({Hub, name: Hub})
    :ok = Hub.register(Hub, self(), %{mode: :all, db: ctx.db, user_id: "admin", is_admin: true})

    call = %{
      verb: "register-host",
      principal: {:user, "admin"},
      origin: "user:admin",
      params: %{}
    }

    assert {:ok, _} =
             Placement.register_host_with_firehose(
               ctx.db,
               "alpha",
               %{
                 ssh: "operator@alpha",
                 base_dir: "/tmp/alpha",
                 cli_bin: "/tmp/tightbeam",
                 adapter_bin_dir: "/tmp/adapters"
               },
               call
             )

    _barrier = Hub.sequence(Hub, self())
    assert_received {:firehose_notice, %{"class" => "host.registered"} = notice}
    Hub.delivered(Hub, self())
    assert notice["payload"] == StateResources.host(StateResources.query_host(ctx.db, "alpha"))
    assert Map.keys(notice["payload"]) |> Enum.sort() == ["host", "rowVersion"]

    for {token, user, admin} <- [
          {ctx.admin.token, "admin", true},
          {ctx.operator.token, "operator", false},
          {ctx.session.cli_token, "admin", false}
        ] do
      response = get(ctx.opts, "/api/hosts/alpha", token)
      assert response.status == 200
      assert JSON.decode!(response.resp_body)["item"] == notice["payload"]
      assert StateVisibility.visible?(ctx.db, notice, user, admin)

      assert {:ok, notice["payload"]} ==
               Rebuild.fetch(ctx.db, "host.registered", notice["refs"], user, admin)
    end

    assert get(ctx.opts, "/api/hosts/alpha", "bad-token").status == 401
    assert conn(:get, "/api/hosts/alpha") |> Router.call(ctx.opts) |> Map.fetch!(:status) == 401

    assert JSON.decode!(get(ctx.opts, "/api/host-env", ctx.operator.token).resp_body)["items"] ==
             JSON.decode!(get(ctx.opts, "/api/host-env", ctx.admin.token).resp_body)["items"]

    harness = hd(Harness.all()).wire_name()

    assert %{changed: true, projection: %{row_version: version}} =
             Placement.set_env_overlay_with_firehose(
               ctx.db,
               "alpha",
               harness,
               "D1_TEST_VALUE",
               "changed-private-value",
               "user:admin",
               %{call | verb: "host-env-set"}
             )

    assert is_integer(version) and version > 0
    environment = hd(D1Read.collection(ctx.db, ctx.base_dir, :host_environment, %{}))
    refs = Map.take(environment, ["host", "harness", "name"])
    assert {:ok, rebuilt} = Rebuild.fetch(ctx.db, "host_env.updated", refs, "admin", true)

    assert Rebuild.fetch(ctx.db, "host_env.updated", refs, "operator", false) ==
             {:ok, rebuilt}

    assert rebuilt == environment
    assert rebuilt["value"] == nil
    assert rebuilt["valuePresent"] == true
    assert StateVisibility.config_visible?(false)
    assert StateVisibility.user_visible?(false)
    assert StateVisibility.host_environment_visible?(false)
  end

  @tag :tmp_dir
  @tag d1_guarded_restart: true
  test "stamped environment first change noop unset and guarded restart preserve canonical parity",
       %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "firehose_d1_restart.exs",
      "guarded-environment-parity: ok"
    )
  end

  test "a malformed installed kungfu bundle fails D1 list and detail with one warning each",
       ctx do
    # The manifest lacks its required purpose; the KeyError's message quotes
    # the manifest, so the marker would reach a log that kept the message.
    plant_kungfu_manifest(ctx.base_dir, "probe", ~s(secret = "secret-marker"\n))

    for {path, phase} <- [{"/api/kungfu", "d1_collection"}, {"/api/kungfu/probe", "d1_detail"}] do
      {response, log} =
        ExUnit.CaptureLog.with_log(fn -> get(ctx.opts, path, ctx.admin.token) end)

      assert response.status == 500

      assert response.resp_body ==
               ~s({"schemaVersion":1,"resource":"kungfu","error":{"code":"projection_invalid"}})

      assert Regex.scan(~r/state projection failed[^\n]*/, log) == [
               [~s(state projection failed phase=#{phase} resource="kungfu" error=KeyError)]
             ]

      refute log =~ "secret-marker"
      refute response.resp_body =~ "secret-marker"
    end
  end

  # Commit a bundle manifest to the identity repository's live branch.
  defp plant_kungfu_manifest(base_dir, name, content) do
    dir = Path.join(base_dir, "identity")
    file = Path.join(base_dir, "planted-manifest.toml")
    File.write!(file, content)
    index = Path.join(base_dir, "planted-index")

    env = [
      {"GIT_INDEX_FILE", index},
      {"GIT_AUTHOR_NAME", "test"},
      {"GIT_AUTHOR_EMAIL", "test@example.invalid"},
      {"GIT_COMMITTER_NAME", "test"},
      {"GIT_COMMITTER_EMAIL", "test@example.invalid"}
    ]

    git = fn args ->
      {out, 0} = System.cmd("git", args, cd: dir, env: env)
      String.trim(out)
    end

    blob = git.(["hash-object", "-w", file])
    git.(["read-tree", "tightbeam/live"])
    git.(["update-index", "--add", "--cacheinfo", "100644,#{blob},kungfu/#{name}/manifest.toml"])
    tree = git.(["write-tree"])
    commit = git.(["commit-tree", tree, "-p", "tightbeam/live", "-m", "plant"])
    git.(["update-ref", "refs/heads/tightbeam/live", commit])
  end

  defp get(opts, path, bearer) do
    conn(:get, path)
    |> put_req_header("authorization", "Bearer #{bearer}")
    |> Router.call(opts)
  end

  defp decode_cursor(cursor) do
    cursor |> Base.url_decode64!(padding: false) |> JSON.decode!()
  end
end
