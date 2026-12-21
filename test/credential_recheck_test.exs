defmodule Tightbeam.CredentialRecheckTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{Credentials, DB, Gateway, Homes, Placement, Schema}

  setup context do
    provider = Map.get(context, :provider, :anthropic)
    harness = if provider == :openai, do: :codex, else: :claude

    base =
      Path.join(System.tmp_dir!(), "credential-recheck-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(base) end)
    db = start_supervised!({DB, path: ":memory:", name: :credential_recheck_db})
    :ok = Schema.ensure_all(db)
    host = Placement.local_host_name()
    home = Homes.home_path(base, host, harness)
    path = Credentials.credential_path(home, provider)
    File.mkdir_p!(home)
    File.write!(path, "banked-credential-fixture")
    metadata_path = Credentials.metadata_path(base, host, provider, "shared")
    File.mkdir_p!(Path.dirname(metadata_path))

    metadata = %{
      "kind" => "subscription",
      "onboarded" => false,
      "present_but_unverified" => %{"finish" => "park_fenced"},
      "custom" => "preserved"
    }

    File.write!(metadata_path, JSON.encode!(metadata))
    response = start_supervised!({Agent, fn -> {:ok, %{status: 200}} end})
    parent = self()

    config = %{
      base_dir: base,
      db: db,
      account_credential_transport: fn target, request ->
        assert target.host_name == host
        assert List.last(request.command) == path
        send(parent, :provider_checked)

        case Agent.get(response, & &1) do
          :blocked ->
            send(parent, {:probe_blocked, self()})

            receive do
              {:release_probe, result} -> result
            end

          result ->
            result
        end
      end
    }

    server =
      start_supervised!(
        {Credentials,
         name: Credentials.server(host),
         base_dir: base,
         machine: host,
         start: fn ^provider, kind ->
           Credentials.verify_banked_credential(config, provider, host, kind)
         end,
         stop: fn _ -> flunk("recheck must not stop the serving runtime") end,
         onboarders: %{provider => fn _ -> flunk("recheck must not sign in") end}}
      )

    %{
      provider: provider,
      config: config,
      server: server,
      response: response,
      path: path,
      metadata_path: metadata_path
    }
  end

  for provider <- [:anthropic, :openai] do
    @tag provider: provider
    test "#{provider} on-demand API clears the durable marker without changing the credential",
         ctx do
      handler = Gateway.handlers(ctx.config)["onboard"]

      assert %{ok: true, status: "verified"} =
               handler.(%{
                 principal: {:process, "credential-test"},
                 origin: "process:credential-test",
                 params: %{provider: Atom.to_string(ctx.provider), phase: "recheck"}
               })

      assert_receive :provider_checked
      assert Credentials.status(ctx.provider, ctx.server) == :onboarded
      assert File.read!(ctx.path) == "banked-credential-fixture"
      metadata = JSON.decode!(File.read!(ctx.metadata_path))
      refute Map.has_key?(metadata, "present_but_unverified")
      assert metadata["custom"] == "preserved"
      assert metadata["onboarded"]
    end
  end

  for provider <- [:anthropic, :openai] do
    @tag provider: provider
    test "#{provider} admission recovers stale verification on the next attempt", ctx do
      assert Credentials.admission_status(ctx.provider, ctx.server) == :onboarded
      assert_receive :provider_checked
      assert Credentials.admission_status(ctx.provider, ctx.server) == :onboarded
      refute_receive :provider_checked
    end
  end

  for provider <- [:anthropic, :openai] do
    @tag provider: provider
    test "#{provider} provider rejection stays unverified and visible across owner restart",
         ctx do
      Agent.update(ctx.response, fn _ -> {:ok, %{status: 401}} end)

      assert {:error, {:credential_rejected, {:http_status, 401}}} =
               Credentials.recheck(ctx.provider, ctx.server)

      assert {:needs_onboarding, {:present_but_unverified, cause}} =
               Credentials.status(ctx.provider, ctx.server)

      assert cause["recheck"] =~ "credential_rejected"
      metadata = JSON.decode!(File.read!(ctx.metadata_path))
      assert metadata["present_but_unverified"] == cause
      assert metadata["custom"] == "preserved"
      assert File.read!(ctx.path) == "banked-credential-fixture"
      GenServer.stop(ctx.server)

      {:ok, restarted} =
        Credentials.start_link(
          name: nil,
          base_dir: ctx.config.base_dir,
          machine: Placement.local_host_name()
        )

      assert {:needs_onboarding, {:present_but_unverified, ^cause}} =
               Credentials.status(ctx.provider, restarted)

      GenServer.stop(restarted)
    end
  end

  for provider <- [:anthropic, :openai] do
    @tag provider: provider
    test "#{provider} expired refreshable login admits runtime renewal without other traffic",
         ctx do
      preload = Path.join(ctx.config.base_dir, "provider-response.cjs")
      called = Path.join(ctx.config.base_dir, "provider-called")

      File.write!(
        preload,
        "global.fetch = async () => { require('node:fs').writeFileSync(" <>
          JSON.encode!(called) <>
          ", 'called'); return { status: 401, headers: { get: () => null }, text: async () => '{}' }; };"
      )

      config =
        ctx.config
        |> Map.delete(:account_credential_transport)
        |> Map.put(
          :sh,
          fn [node | args] ->
            System.cmd(System.find_executable(node), ["--require", preload | args],
              stderr_to_stdout: true
            )
          end
        )

      server = ctx.server

      :sys.replace_state(server, fn state ->
        %{
          state
          | start: fn provider, kind ->
              Credentials.verify_banked_credential(
                config,
                provider,
                Placement.local_host_name(),
                kind
              )
            end
        }
      end)

      handler = Gateway.handlers(config)["onboard"]

      call = %{
        principal: {:process, "credential-test"},
        origin: "process:credential-test",
        params: %{provider: Atom.to_string(ctx.provider), phase: "recheck"}
      }

      cases = [{1, :credential_expired}, {nil, :credential_expiry_unknown}]

      cases =
        if ctx.provider == :openai,
          do: cases ++ [{:opaque, :credential_expiry_unknown}],
          else: cases

      for {expiry, reason} <- cases do
        fixture = subscription_fixture(ctx.provider, expiry)

        without_refresh =
          case ctx.provider do
            :anthropic -> update_in(fixture["claudeAiOauth"], &Map.delete(&1, "refreshToken"))
            :openai -> update_in(fixture["tokens"], &Map.delete(&1, "refresh_token"))
          end

        File.write!(ctx.path, JSON.encode!(without_refresh))

        assert {:error, {:credential_verification_unavailable, ^reason}} =
                 Credentials.recheck(ctx.provider, server)

        assert {:needs_onboarding, {:present_but_unverified, _}} =
                 Credentials.admission_status(ctx.provider, server)

        File.write!(ctx.path, JSON.encode!(fixture))
        bytes = File.read!(ctx.path)

        assert {:error, {:credential_verification_unavailable, {^reason, :refresh_token_present}}} =
                 Credentials.recheck(ctx.provider, server)

        assert :onboarded = Credentials.admission_status(ctx.provider, server)
        assert %{ok: true, status: "refresh_required"} = handler.(call)

        assert {:needs_onboarding, {:present_but_unverified, cause}} =
                 Credentials.status(ctx.provider, server)

        refute cause["recheck"] =~ "credential_rejected"
        assert File.read!(ctx.path) == bytes
        refute File.exists?(called)
      end

      File.write!(
        ctx.path,
        JSON.encode!(
          subscription_fixture(ctx.provider, System.system_time(:millisecond) + 60_000)
        )
      )

      assert {:error, {:credential_rejected, {:http_status, 401}}} =
               Credentials.recheck(ctx.provider, server)

      assert File.read!(called) == "called"

      assert {:needs_onboarding, {:present_but_unverified, _}} =
               Credentials.admission_status(ctx.provider, server)

      assert %{code: "needs_onboarding"} = handler.(call)
      # The admitted runtime owns renewal. Simulate its renewed file and a
      # successful provider response; the next recheck must clear the marker.
      File.write!(
        preload,
        "global.fetch = async () => ({status: 200, headers: {get: () => null}, text: async () => '{}'});"
      )

      assert :onboarded = Credentials.admission_status(ctx.provider, server)
      assert %{ok: true, status: "verified"} = handler.(call)
      refute Map.has_key?(JSON.decode!(File.read!(ctx.metadata_path)), "present_but_unverified")
    end

    @tag provider: provider
    test "#{provider} a slow recheck leaves both providers' status responsive", ctx do
      other = if ctx.provider == :openai, do: :anthropic, else: :openai

      other_path =
        Credentials.credential_path(ctx.config.base_dir, Placement.local_host_name(), other)

      File.mkdir_p!(Path.dirname(other_path))
      File.write!(other_path, "other-banked-fixture")

      metadata_path =
        Credentials.metadata_path(
          ctx.config.base_dir,
          Placement.local_host_name(),
          other,
          "shared"
        )

      File.mkdir_p!(Path.dirname(metadata_path))
      File.write!(metadata_path, JSON.encode!(%{"kind" => "subscription", "onboarded" => true}))
      Agent.update(ctx.response, fn _ -> :blocked end)
      recheck = Task.async(fn -> Credentials.recheck(ctx.provider, ctx.server) end)
      assert_receive :provider_checked
      assert_receive {:probe_blocked, probe}
      on_exit(fn -> send(probe, {:release_probe, {:error, :test_finished}}) end)
      joined = :gen_server.send_request(ctx.server, {:recheck, ctx.provider})
      # Same-sender barrier: the second recheck has joined before the probe finishes.
      assert Credentials.kind(ctx.provider, ctx.server) == :subscription
      own_status = Task.async(fn -> Credentials.status(ctx.provider, ctx.server) end)
      other_status = Task.async(fn -> Credentials.status(other, ctx.server) end)
      assert {:needs_onboarding, {:present_but_unverified, _}} = Task.await(own_status, 1_000)
      assert :onboarded = Task.await(other_status, 1_000)
      send(probe, {:release_probe, {:ok, %{status: 200}}})
      assert Task.await(recheck, 1_000) == :ok
      assert :gen_server.receive_response(joined, 1_000) == {:reply, :ok}
      refute_receive :provider_checked
      assert Credentials.status(ctx.provider, ctx.server) == :onboarded
    end
  end

  for provider <- [:anthropic, :openai] do
    @tag provider: provider
    test "#{provider} onboarding cancels an in-flight check of the previous login", ctx do
      Agent.update(ctx.response, fn _ -> :blocked end)
      recheck = Task.async(fn -> Credentials.recheck(ctx.provider, ctx.server) end)
      assert_receive {:probe_blocked, probe}
      on_exit(fn -> send(probe, {:release_probe, {:error, :test_finished}}) end)
      before = File.read!(ctx.metadata_path)
      assert {:ok, _path, lease} = Credentials.begin_onboard(ctx.provider, ctx.server)
      assert Task.await(recheck, 1_000) == {:error, :lifecycle_changed}
      send(probe, {:release_probe, {:ok, %{status: 200}}})
      assert File.read!(ctx.metadata_path) == before
      assert :ok = Credentials.cancel_onboard(ctx.provider, lease, ctx.server)

      assert {:needs_onboarding, {:present_but_unverified, _}} =
               Credentials.status(ctx.provider, ctx.server)
    end
  end

  defp subscription_fixture(:anthropic, expiry) do
    %{
      "claudeAiOauth" => %{
        "accessToken" => "fixture-access",
        "refreshToken" => "fixture-refresh",
        "expiresAt" => expiry
      }
    }
  end

  defp subscription_fixture(:openai, :opaque) do
    %{
      "tokens" => %{
        "access_token" => "opaque-fixture",
        "refresh_token" => "fixture-refresh",
        "account_id" => "fixture-account"
      }
    }
  end

  defp subscription_fixture(:openai, expiry) do
    claims = if expiry, do: %{"exp" => div(expiry, 1000)}, else: %{}
    payload = Base.url_encode64(JSON.encode!(claims), padding: false)

    %{
      "tokens" => %{
        "access_token" => "e30." <> payload <> ".fixture",
        "refresh_token" => "fixture-refresh",
        "account_id" => "fixture-account"
      }
    }
  end

  test "a managed home retains its failed recheck only for the checked epoch", ctx do
    alias Tightbeam.ProviderAccounts
    :ok = ProviderAccounts.ensure_schema(ctx.config.db)
    :ok = ProviderAccounts.ensure_home_schema(ctx.config.db)
    :ok = Tightbeam.AccountWriter.ensure_schema(ctx.config.db)
    host = Placement.local_host_name()
    base = ctx.config.base_dir

    assert {:ok, :ok} =
             ProviderAccounts.record_existing_shared(
               ctx.config.db,
               host,
               :anthropic,
               :claude,
               :subscription,
               "signed_in",
               "ok",
               1
             )

    slot = Homes.home_path(base, host, :claude)
    pointer = %{epoch: "checked-home", path: Homes.login_home(slot, "checked-home")}

    assert {:ok, :ok} =
             ProviderAccounts.publish_home(ctx.config.db, host, :claude, "shared", pointer, nil)

    {:ok, server} =
      Credentials.start_link(
        name: nil,
        base_dir: base,
        machine: host,
        provider_accounts_db: ctx.config.db,
        start: fn _, _ -> {:error, :credential_rejected} end
      )

    assert {:error, :credential_rejected} = Credentials.recheck(:anthropic, server)
    GenServer.stop(server)

    {:ok, restarted} =
      Credentials.start_link(
        name: nil,
        base_dir: base,
        machine: host,
        provider_accounts_db: ctx.config.db
      )

    assert {:needs_onboarding, {:present_but_unverified, _}} =
             Credentials.status(:anthropic, restarted)

    GenServer.stop(restarted)

    replacement = %{
      epoch: "replacement-home",
      path: Homes.login_home(slot, "replacement-home")
    }

    assert {:ok, :ok} =
             ProviderAccounts.publish_home(
               ctx.config.db,
               host,
               :claude,
               "shared",
               replacement,
               nil
             )

    {:ok, replaced} =
      Credentials.start_link(
        name: nil,
        base_dir: base,
        machine: host,
        provider_accounts_db: ctx.config.db
      )

    assert :onboarded = Credentials.status(:anthropic, replaced)
    GenServer.stop(replaced)
  end

  for provider <- [:anthropic, :openai] do
    @tag provider: provider
    test "#{provider} an unavailable provider never clears the failure marker", ctx do
      Agent.update(ctx.response, fn _ -> {:error, :timeout} end)

      assert {:needs_onboarding, {:present_but_unverified, _}} =
               Credentials.admission_status(ctx.provider, ctx.server)

      refute JSON.decode!(File.read!(ctx.metadata_path))["onboarded"]
    end
  end
end
