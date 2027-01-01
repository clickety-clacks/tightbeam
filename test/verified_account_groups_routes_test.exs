defmodule Tightbeam.VerifiedAccountGroupsRoutesTest do
  use Tightbeam.TestCase, async: false
  import Plug.Conn
  import Plug.Test
  alias Tightbeam.{DB, Devices, ProviderAccounts, Schema}
  alias Tightbeam.Wire.Router

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    :ok = ProviderAccounts.ensure_schema(db)
    :ok = ProviderAccounts.ensure_home_schema(db)
    :ok = Tightbeam.AccountWriter.ensure_schema(db)
    :ok = Tightbeam.Capacity.Store.ensure_schema(db)
    Devices.add_user(db, "admin", true)
    Devices.add_user(db, "reader", false)
    %{db: db, options: [db: db, cli_token: "synthetic-auth", provider_accounts_enabled: true]}
  end

  test "verified read distinguishes legacy keys, fresh evidence, and current logins", c do
    a = registration(c.db, "machine-a")
    b = registration(c.db, "machine-b")
    other = registration(c.db, "machine-c")

    DB.query(
      c.db,
      "UPDATE provider_accounts SET identityKey='synthetic-a', identityReason=NULL WHERE id=?1",
      [a]
    )

    assert {200,
            %{
              "groups" => [],
              "membershipComplete" => false,
              "unverifiedRegistrationIds" => unresolved
            }} = read(c)

    assert Enum.sort(unresolved) == Enum.sort([a, b, other])
    sign_in(c.db, a, "synthetic-a")
    sign_in(c.db, b, "synthetic-a")
    sign_in(c.db, other, "synthetic-distinct")

    assert {200,
            %{"groups" => groups, "membershipComplete" => true, "unverifiedRegistrationIds" => []}} =
             read(c)

    assert length(groups) == 2
    assert Enum.any?(groups, &(&1["registrationIds"] == Enum.sort([a, b])))
    assert Enum.all?(groups, &(&1["evidence"] == ["provider_verified"]))
    refute JSON.encode!(groups) =~ "synthetic"
    # Missing fresh evidence may retain a legacy key, but cannot retain provenance.
    row = ProviderAccounts.get(c.db, a)

    {:ok, identity} =
      ProviderAccounts.check_sign_in_identity(c.db, row, %{
        "identityKey" => nil,
        "identityReason" => "not_exposed_by_provider"
      })

    assert {:ok, :ok} = ProviderAccounts.mark_signed_in(c.db, a, identity)
    assert {200, %{"unverifiedRegistrationIds" => [^a], "membershipComplete" => false}} = read(c)
    assert {401, _} = read(c, "wrong")

    assert {503, _} =
             read(%{c | options: Keyword.put(c.options, :provider_accounts_enabled, false)})
  end

  test "workspace-only provider evidence cannot establish same-account membership", c do
    a = registration(c.db, "machine-a")
    b = registration(c.db, "machine-b")

    for id <- [a, b] do
      {:ok, identity} =
        ProviderAccounts.check_sign_in_identity(c.db, ProviderAccounts.get(c.db, id), %{
          "identityKey" => "synthetic-workspace",
          "identityReason" => nil,
          "identityScope" => "workspace"
        })

      assert {:ok, :ok} = ProviderAccounts.mark_signed_in(c.db, id, identity)
    end

    assert {200,
            %{
              "groups" => [],
              "membershipComplete" => false,
              "unverifiedRegistrationIds" => unresolved
            }} = read(c)

    assert Enum.sort(unresolved) == Enum.sort([a, b])
    assert {200, _} = write(c, confirmation(c.db, [a, b], "same_account"))
    assert {200, %{"groups" => [%{"evidence" => ["operator_verified"]}]}} = read(c)
  end

  test "home publication advances the login without carrying old evidence", c do
    a = registration(c.db, "machine-a")
    sign_in(c.db, a, "synthetic-a")
    assert {200, %{"membershipComplete" => true}} = read(c)
    # Availability is independent from identity: rejection does not replace a login.
    DB.query(c.db, "UPDATE provider_accounts SET loginState='needs_sign_in' WHERE id=?1", [a])
    assert {200, %{"membershipComplete" => true}} = read(c)

    assert {:ok, :ok} =
             ProviderAccounts.publish_home(
               c.db,
               "machine-a",
               "codex",
               "shared",
               %{epoch: "synthetic-epoch", path: "/synthetic/managed-home"},
               nil
             )

    assert {200,
            %{"groups" => [], "unverifiedRegistrationIds" => [^a], "membershipComplete" => false}} =
             read(c)

    sign_in(c.db, a, "synthetic-a")
    assert {200, %{"membershipComplete" => true}} = read(c)
    # Canonical staged activation retires a committed managed home before the
    # replacement is committed. Old membership must not survive that switch.
    assert {:ok, :ok} = ProviderAccounts.retire_shared_home(c.db, "machine-a", "codex")
    assert {200, %{"groups" => [], "unverifiedRegistrationIds" => [^a]}} = read(c)
  end

  test "operator confirmations are explicit, correctable, withdrawable and login-bound", c do
    a = registration(c.db, "machine-a", "anthropic", "claude")
    b = registration(c.db, "machine-b", "anthropic", "claude")
    body = confirmation(c.db, [a, b], "same_account")
    assert {403, _} = write(c, body, "?asUser=reader")
    assert {200, %{"attestationId" => first}} = write(c, body)

    assert {200,
            %{"groups" => [%{"evidence" => ["operator_verified"]}], "membershipComplete" => true}} =
             read(c)

    assert {200, _} = write(c, confirmation(c.db, [a], "standalone"))
    assert {200, %{"unverifiedRegistrationIds" => [^b]}} = read(c)

    assert {200, %{"attestationId" => next}} =
             write(c, confirmation(c.db, [a, b], "same_account"))

    assert {409, _} = write(c, %{"action" => "withdraw", "attestationId" => first})
    assert {200, _} = write(c, %{"action" => "withdraw", "attestationId" => next})
    assert {200, %{"groups" => []}} = read(c)
    assert {200, _} = write(c, body)
    assert {:ok, :ok} = ProviderAccounts.mark_replacement_pending(c.db, a)
    assert {200, %{"groups" => []}} = read(c)
    assert {409, _} = write(c, body)
  end

  test "operator input never merges different providers or known distinct identities", c do
    a = registration(c.db, "machine-a")
    b = registration(c.db, "machine-b")
    claude = registration(c.db, "machine-c", "anthropic", "claude")
    sign_in(c.db, a, "synthetic-a")
    sign_in(c.db, b, "synthetic-b")
    assert {409, _} = write(c, confirmation(c.db, [a, b], "same_account"))
    assert {409, _} = write(c, confirmation(c.db, [a, claude], "same_account"))
    assert {200, %{"groups" => groups, "unverifiedRegistrationIds" => [^claude]}} = read(c)
    assert length(groups) == 2
  end

  test "capacity membership excludes API keys and accepts explicitly verified discovered logins",
       c do
    a = registration(c.db, "machine-a", "anthropic", "claude")
    key = registration(c.db, "machine-key")
    DB.query(c.db, "UPDATE provider_accounts SET kind='api_key' WHERE id=?1", [key])
    DB.query(c.db, "UPDATE provider_accounts SET signedInAt=NULL WHERE id=?1", [a])
    assert {200, %{"unverifiedRegistrationIds" => [^a]}} = read(c)
    assert {200, _} = write(c, confirmation(c.db, [a], "standalone"))
    assert {200, %{"membershipComplete" => true}} = read(c)
    assert {:ok, :ok} = ProviderAccounts.mark_replacement_pending(c.db, a)
    assert {200, %{"groups" => [], "unverifiedRegistrationIds" => [^a]}} = read(c)
  end

  test "standalone confirmations cannot claim operator evidence for provider aliases", c do
    a = registration(c.db, "machine-a")
    b = registration(c.db, "machine-b")
    sign_in(c.db, a, "synthetic-a")
    sign_in(c.db, b, "synthetic-a")
    assert {409, _} = write(c, confirmation(c.db, [a], "standalone"))
    # An explicit standalone claim made before another alias is discovered must
    # stop contributing operator evidence once that provider alias is observed.
    c_id = registration(c.db, "machine-c")
    assert {200, _} = write(c, confirmation(c.db, [c_id], "standalone"))

    [[group]] =
      elem(
        DB.query(c.db, "SELECT groupId FROM verified_login_evidence WHERE accountId=?1", [a]),
        1
      )

    login = ProviderAccounts.get(c.db, c_id)["signedInAt"]

    DB.query(c.db, "INSERT INTO verified_login_evidence VALUES (?1, ?2, ?3)", [c_id, login, group])

    assert {200, %{"groups" => [returned]}} = read(c)
    assert returned["registrationIds"] == Enum.sort([a, b, c_id])
    assert returned["evidence"] == ["provider_verified"]
    # An unrelated valid confirmation remains possible despite that stale claim.
    other = registration(c.db, "machine-other", "anthropic", "claude")
    assert {200, _} = write(c, confirmation(c.db, [other], "standalone"))
  end

  test "later provider conflicts invalidate the entire operator assertion", c do
    a = registration(c.db, "machine-a")
    b = registration(c.db, "machine-b")
    assert {200, _} = write(c, confirmation(c.db, [a, b], "same_account"))
    # Evidence arrives for these exact logins, as if it were committed by sign-in.
    Enum.each([{a, "group_synthetic_a"}, {b, "group_synthetic_b"}], fn {id, group} ->
      login = ProviderAccounts.get(c.db, id)["signedInAt"]

      DB.query(c.db, "INSERT INTO verified_login_evidence VALUES (?1, ?2, ?3)", [id, login, group])
    end)

    assert {200, %{"groups" => groups}} = read(c)
    assert length(groups) == 2
    assert Enum.all?(groups, &(&1["evidence"] == ["provider_verified"]))
  end

  test "allowance revisions prevent old frames and late results crossing a binding change", c do
    alias Tightbeam.{AllowanceBindings, VerifiedAccountGroups}
    alias Tightbeam.Capacity.Collector
    alias Tightbeam.DB.Txn
    id = registration(c.db, "allowance-machine")
    sign_in(c.db, id, "synthetic-allowance-a")

    account = fn ->
      Map.put(
        ProviderAccounts.get(c.db, id),
        "allowanceRevision",
        AllowanceBindings.revision(c.db, id)
      )
    end

    sample = fn used ->
      [[group]] =
        elem(
          DB.query(c.db, "SELECT groupId FROM verified_login_evidence WHERE accountId=?1", [id]),
          1
        )

      %{
        allowance_evidence: %{scope: :provider_allowance, group_id: group},
        plan: "free",
        observed_at: 1000,
        diagnostics: [],
        subscription: %{},
        windows: [
          %{
            id: "primary",
            name: "Primary",
            scope: "account",
            model: nil,
            used_percent: used,
            resets_at: 9_999_999,
            window_seconds: 300
          }
        ]
      }
    end

    # Even a current binding cannot turn a context-only success into native proof.
    assert {:ok, _, _} =
             Collector.record(
               c.db,
               account.(),
               {:ok, sample.(10) |> Map.delete(:allowance_evidence)},
               500,
               501
             )

    assert {200, %{"results" => [%{"sample" => nil}]}} =
             request(
               c,
               :get,
               "/api/capacity?refresh=cache&verifiedAllowance=true",
               nil,
               "synthetic-auth"
             )

    old_observation = sample.(99)
    old = account.()
    assert {:ok, _, _} = Collector.record(c.db, old, {:ok, sample.(25)}, 1000, 1001)
    assert {200, %{"allowanceRevisions" => revisions}} = read(c)
    first = revisions[id]
    assert is_binary(first)

    native = fn ->
      request(
        c,
        :get,
        "/api/capacity?refresh=cache&verifiedAllowance=true",
        nil,
        "synthetic-auth"
      )
    end

    assert {200, %{"results" => [%{"sample" => old_frame}]}} = native.()
    assert old_frame["allowanceRevision"] == first

    [[group_a]] =
      elem(
        DB.query(c.db, "SELECT groupId FROM verified_login_evidence WHERE accountId=?1", [id]),
        1
      )

    change = fn group ->
      VerifiedAccountGroups.transaction(c.db, fn txn ->
        Txn.q(txn, "UPDATE verified_login_evidence SET groupId=?2 WHERE accountId=?1", [id, group])
      end)
    end

    ordinary_state = fn ->
      {DB.query(c.db, "SELECT * FROM capacity_observations WHERE accountId=?1", [id]),
       DB.query(c.db, "SELECT * FROM capacity_windows WHERE accountId=?1", [id])}
    end

    before_switch = ordinary_state.()
    change.("group_synthetic_allowance_b")
    assert ordinary_state.() == before_switch
    second = AllowanceBindings.revision(c.db, id)
    refute second == first
    assert {200, %{"results" => [%{"sample" => nil, "summary" => summary}]}} = native.()
    assert summary["plan"] == nil
    assert :superseded = Collector.record(c.db, old, {:ok, old_observation}, 2000, 2001)

    assert :superseded =
             Collector.record(c.db, old, {:error, %{code: "UPSTREAM_TIMEOUT"}}, 2002, 2003)

    assert {:ok, _, _} =
             Collector.record(c.db, account.(), {:error, %{code: "UPSTREAM_TIMEOUT"}}, 2100, 2101)

    assert {200, %{"results" => [%{"sample" => nil}]}} = native.()
    before_return = ordinary_state.()
    change.(group_a)
    assert ordinary_state.() == before_return
    third = AllowanceBindings.revision(c.db, id)
    refute third in [first, second]
    refute old_frame["allowanceRevision"] == third
    assert {:ok, _, _} = Collector.record(c.db, account.(), {:ok, sample.(40)}, 3000, 3001)

    assert {200, %{"results" => [%{"sample" => current, "summary" => native_summary}]}} =
             native.()

    # A context-only success updates ordinary reads without displacing native proof.
    unverified =
      sample.(90)
      |> Map.delete(:allowance_evidence)
      |> Map.put(:plan, "synthetic-context-plan")
      |> Map.put(:subscription, %{status: "lapsed", observed_at: 3051, period_end_at: 3051})

    assert {:ok, _, _} = Collector.record(c.db, account.(), {:ok, unverified}, 3050, 3051)

    assert {200,
            %{
              "results" => [
                %{"sample" => still_valid, "summary" => still_summary, "error" => nil}
              ]
            }} = native.()

    assert still_summary["plan"] == native_summary["plan"]
    assert still_summary["subscriptionStatus"] == "free"
    assert still_summary["usageObservedAt"] == native_summary["usageObservedAt"]
    assert still_valid["windows"] == current["windows"]
    assert still_valid["allowanceRevision"] == third
    assert current["allowanceRevision"] == third
    assert hd(current["windows"])["usedPercent"] == 40

    assert {200, %{"results" => [%{"sample" => ordinary}]}} =
             request(c, :get, "/api/capacity?refresh=cache", nil, "synthetic-auth")

    assert hd(ordinary["windows"])["usedPercent"] == 90
    assert ordinary["plan"] == "synthetic-context-plan"
    # Re-observing the same verified binding must not rotate or clear it.
    change.(group_a)
    assert AllowanceBindings.revision(c.db, id) == third
    assert {200, %{"allowanceRevisions" => stable}} = read(c)
    assert stable[id] == third

    assert {:ok, _, _} =
             Collector.record(c.db, account.(), {:error, %{code: "UPSTREAM_TIMEOUT"}}, 3100, 3101)

    assert {200,
            %{
              "results" => [
                %{
                  "sample" => retained,
                  "summary" => retained_summary,
                  "status" => "stale",
                  "error" => %{"code" => "UPSTREAM_TIMEOUT"}
                }
              ]
            }} = native.()

    # Latest registration read status is retained, but its unrelated ordinary
    # plan, entitlement dates and usage cannot enter the proven native summary.
    assert retained_summary["plan"] == "free"
    assert retained_summary["subscriptionStatus"] == "free"
    assert retained_summary["subscriptionPeriodEndAt"] == nil
    assert retained_summary["usageObservedAt"] == native_summary["usageObservedAt"]
    assert retained["allowanceRevision"] == third
    assert retained["windows"] == current["windows"]
  end

  test "unbound legacy capacity remains ordinary-readable but is not native eligible", c do
    alias Tightbeam.Capacity.{Selection, Store}
    id = registration(c.db, "legacy-machine")
    # A legacy normalized observation has no verified allowance revision.
    legacy = %{
      plan: "free",
      observed_at: 1,
      diagnostics: [],
      subscription: %{},
      windows: [
        %{
          id: "primary",
          name: "Primary",
          scope: "account",
          model: nil,
          used_percent: 25,
          resets_at: 9_999_999,
          window_seconds: 300
        }
      ]
    }

    DB.transaction(c.db, fn txn ->
      {:ok, _, next} = Store.record_in_txn(txn, id, {:ok, legacy}, 1, 2)
      Selection.put_in_txn(txn, id, next)
    end)

    assert {200, %{"results" => [%{"sample" => ordinary}]}} =
             request(c, :get, "/api/capacity?refresh=cache", nil, "synthetic-auth")

    assert ordinary["plan"] == "free"

    ordinary_state = fn ->
      {DB.query(c.db, "SELECT * FROM capacity_observations WHERE accountId=?1", [id]),
       DB.query(c.db, "SELECT * FROM capacity_windows WHERE accountId=?1", [id])}
    end

    before_binding = ordinary_state.()
    assert {200, %{"allowanceRevisions" => %{}}} = read(c)
    sign_in(c.db, id, "synthetic-first-binding")
    assert ordinary_state.() == before_binding

    assert {200, %{"results" => [%{"sample" => after_binding}]}} =
             request(c, :get, "/api/capacity?refresh=cache", nil, "synthetic-auth")

    assert Map.delete(after_binding, "ageSeconds") == Map.delete(ordinary, "ageSeconds")

    assert {200, %{"results" => [%{"sample" => nil}]}} =
             request(
               c,
               :get,
               "/api/capacity?refresh=cache&verifiedAllowance=true",
               nil,
               "synthetic-auth"
             )
  end

  defp registration(db, host, provider \\ "openai", harness \\ "codex") do
    assert {:ok, :ok} =
             ProviderAccounts.record_existing_shared(
               db,
               host,
               provider,
               harness,
               "subscription",
               "signed_in",
               "ok",
               42
             )

    ProviderAccounts.shared_id(db, harness, host)
  end

  defp sign_in(db, id, key) do
    {:ok, identity} =
      ProviderAccounts.check_sign_in_identity(db, ProviderAccounts.get(db, id), %{
        "identityKey" => key,
        "identityReason" => nil,
        "identityScope" => "provider_account"
      })

    assert {:ok, :ok} = ProviderAccounts.mark_signed_in(db, id, identity)
  end

  defp confirmation(db, ids, mode) do
    %{
      "action" => "confirm",
      "confirmation" => mode,
      "members" =>
        Enum.map(
          ids,
          &%{"registrationId" => &1, "signedInAt" => ProviderAccounts.get(db, &1)["signedInAt"]}
        )
    }
  end

  defp read(c, token \\ "synthetic-auth"),
    do: request(c, :get, "/api/accounts/verified-groups", nil, token)

  defp write(c, body, query \\ ""),
    do: request(c, :post, "/api/accounts/verification" <> query, body, "synthetic-auth")

  defp request(c, method, path, body, token) do
    response =
      conn(method, path, if(body, do: JSON.encode!(body), else: nil))
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> Router.call(Router.init(c.options))

    {response.status, JSON.decode!(response.resp_body)}
  end
end
