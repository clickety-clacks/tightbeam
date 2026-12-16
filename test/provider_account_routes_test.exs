defmodule Tightbeam.ProviderAccountRoutesTest do
  use Tightbeam.TestCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Tightbeam.{DB, Devices, ProviderAccounts, Schema}
  alias Tightbeam.Capacity.Store
  alias Tightbeam.Wire.Router

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    :ok = ProviderAccounts.ensure_schema(db)
    :ok = Store.ensure_schema(db)
    Devices.add_user(db, "admin", true)
    Devices.add_user(db, "reader", false)

    %{db: db, options: [db: db, cli_token: "synthetic-capacity-auth", provider_accounts_enabled: true]}
  end

  test "account GET routes use closed rows, serving state and authenticated reads",
       %{db: db, options: options} do
    assert {200, %{"accounts" => []}} = get("/api/accounts", options)

    off = Keyword.put(options, :provider_accounts_enabled, false)

    for path <- ["/api/accounts", "/api/accounts/missing"] do
      assert {503,
              %{
                "error" => %{
                  "code" => "PROVIDER_ACCOUNTS_DISABLED",
                  "message" => "Provider accounts are disabled on this gateway."
                }
              }} = get(path, off)

      assert {503, _} = get(path <> "?asUser=reader", off)
      assert {401, _} = get(path, off, "wrong")
    end

    assert {200, %{"accounts" => []}} = get("/api/accounts?asUser=reader", options)
    assert {401, _} = get("/api/accounts", options, "wrong")

    assert {404, %{"error" => %{"code" => "ACCOUNT_NOT_FOUND"}}} =
             get("/api/accounts/missing", options)

    now = System.system_time(:millisecond)

    {:ok, :ok} =
      ProviderAccounts.record_existing_shared(
        db,
        "test-host",
        "openai",
        "codex",
        "subscription",
        "signed_in",
        "ok",
        now
      )

    id = ProviderAccounts.shared_id(db, "codex", "test-host")

    assert {:ok, []} =
             DB.query(
               db,
               "UPDATE provider_accounts SET identityKey = ?2, identityReason = NULL WHERE id = ?1",
               [id, "synthetic-internal-identity"]
             )

    :ok = Tightbeam.Org.put_setting(db, "account-switching:codex", "on")

    assert {200, %{"accounts" => [row]}} = get("/api/accounts", options)

    assert %{
             "id" => ^id,
             "serving" => true,
             "working" => true,
             "switchingEnabled" => true,
             "activity" => nil,
             "lastCheckedAt" => nil,
             "lastError" => nil,
             "limits" => []
           } = row

    assert {200, ^row} = get("/api/accounts/#{id}?asUser=admin", options)

    wire = File.read!(Path.join(__DIR__, "support/fixtures/capacity/accounts-wire.json"))
    expected = JSON.decode!(wire)["account"]["body"]

    assert row ==
             Map.merge(expected, %{
               "id" => id,
               "rowVersion" => row["rowVersion"],
               "signedInAt" => now,
               "updatedAt" => row["updatedAt"]
             })
    refute Map.has_key?(row, "identityKey")
    refute Map.has_key?(row, "email")
    refute Map.has_key?(row, "providerAccountUuid")

    completed_at = now + 2

    assert {:ok, {:ok, _, _}} =
             DB.transaction(db, fn txn ->
               Store.record_in_txn(
                 txn,
                 id,
                 {:error, %{code: "UPSTREAM_TIMEOUT"}},
                 now + 1,
                 completed_at
               )
             end)

    assert {200,
            %{
              "lastCheckedAt" => ^completed_at,
              "lastError" => %{"code" => "UPSTREAM_TIMEOUT"},
              "working" => false
            }} = get("/api/accounts/#{id}", options)
  end

  defp get(path, options, token \\ "synthetic-capacity-auth") do
    response =
      conn(:get, path)
      |> put_req_header("authorization", "Bearer " <> token)
      |> Router.call(Router.init(options))

    {response.status, JSON.decode!(response.resp_body)}
  end
end
