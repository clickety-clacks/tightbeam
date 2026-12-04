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
        Agent.get(response, & &1)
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
    pointer = %{epoch: "checked-home", path: Homes.claude_epoch_home(slot, "checked-home")}

    assert {:ok, :ok} =
             ProviderAccounts.publish_claude_home(ctx.config.db, host, "shared", pointer, nil)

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
      path: Homes.claude_epoch_home(slot, "replacement-home")
    }

    assert {:ok, :ok} =
             ProviderAccounts.publish_claude_home(ctx.config.db, host, "shared", replacement, nil)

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
