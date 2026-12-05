ExUnit.start(autorun: false)

defmodule GuardCredentialRuntime do
  import ExUnit.Assertions
  alias Tightbeam.{Credentials, Gateway, Model, Org}
  alias Tightbeam.GatewayTurnFixture.CoordinatorStub

  def run do
    Tightbeam.GuardGatewayFixture.run!(fn %{db: db, config: config} ->
      Org.create(db, %{
        session_key: "k1",
        display_name: "Main",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("claude-fable-5")
      })

      parent = self()
      {:ok, response} = Agent.start_link(fn -> 200 end)

      config =
        Map.merge(config, %{
          port: 0,
          account_credential_transport: fn target, request ->
            assert target.host_name == "testhost"
            assert request.response == :credential_recheck
            assert ["node", "--no-warnings", "-e", script, path] = request.command
            assert script =~ "https://chatgpt.com/backend-api/wham/accounts/check"
            assert path == Credentials.credential_path(config.base_dir, "testhost", :openai)
            assert File.read!(path) == ~S({"token":"replacement"})
            status = Agent.get(response, & &1)
            send(parent, {:credential_verification, status})
            {:ok, %{status: status}}
          end,
          sh: fn _ -> flunk("unexpected credential shell or warm") end,
          sh_out: fn _ -> flunk("unexpected credential byte probe") end
        })

      children = Gateway.children(config)

      %{start: {Credentials, :start_link, [credential_opts]}} =
        Enum.find(children, &match?(%{id: {Credentials, "testhost"}}, &1))

      try do
        prove(credential_opts, response)
      after
        Agent.stop(response)
      end
    end)
  end

  defp prove(credential_opts, response) do
    parent = self()

    start_result = fn
      {:codex, "shared", "testhost"} = key ->
        send(parent, {:runtime_start, key})
        {:error, :unexpected_runtime_start}

      {:fixture, "shared", "testhost"} = key ->
        send(parent, {:runtime_start, key})
        {:ok, parent, 1}
    end

    {:ok, coordinator} = CoordinatorStub.start_link(start_result)

    opts =
      credential_opts
      |> Keyword.put(:name, nil)
      |> Keyword.put(:stop, fn _provider -> :ok end)
      |> Keyword.put(:resume, fn _provider -> :ok end)
      |> Keyword.put(:onboarders, %{
        openai: fn _state -> {:ok, %{bytes: ~S({"token":"replacement"}), expires_at: nil}} end
      })

    {:ok, server} = Credentials.start_link(opts)

    try do
      assert :ok = Credentials.onboard(:openai, server)
      assert_receive {:credential_verification, 200}
      assert Credentials.status(:openai, server) == :onboarded
      refute_receive {:runtime_start, _}

      Agent.update(response, fn _ -> 401 end)

      assert {:error, {:credential_rejected, {:http_status, 401}}} =
               Credentials.onboard(:openai, server)

      assert_receive {:credential_verification, 401}

      assert {:needs_onboarding, {:present_but_unverified, cause}} =
               Credentials.status(:openai, server)

      assert cause["finish"] =~ "credential_rejected"
      refute_receive {:runtime_start, _}

      fixture_opts =
        credential_opts
        |> Keyword.put(:name, nil)
        |> Keyword.put(:stop, fn _provider -> :ok end)
        |> Keyword.put(:resume, fn _provider -> :ok end)
        |> Keyword.put(:onboarders, %{
          fixture_provider: fn _state ->
            {:ok, %{bytes: "fixture-provider-credential", expires_at: nil}}
          end
        })

      {:ok, fixture_server} = Credentials.start_link(fixture_opts)

      try do
        assert :ok = Credentials.onboard(:fixture_provider, fixture_server)
        assert_receive {:runtime_start, {:fixture, "shared", "testhost"}}
      after
        GenServer.stop(fixture_server)
      end
    after
      GenServer.stop(server)
      GenServer.stop(coordinator)
    end
  end
end

GuardCredentialRuntime.run()
IO.puts("guarded-gateway-credential-runtime: ok")
