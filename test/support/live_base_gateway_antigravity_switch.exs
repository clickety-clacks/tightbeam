defmodule GuardAntigravitySwitchDoorbell do
  use GenServer
  def init(parent), do: {:ok, parent}

  def handle_call({:ensure_lane_quiet, _key}, _from, parent), do: {:reply, :ok, parent}
  def handle_call({:ensure_lane, _key}, _from, parent), do: {:reply, :ok, parent}
end

# Records the guidance each session request carries and the prompts it receives.
defmodule GuardAntigravitySwitchAdapter do
  use GenServer

  def init(parent), do: {:ok, %{parent: parent, models: %{}, next: 1}}

  def handle_call({:new_candidate_session, model, _cwd, _mcp, guidance}, _, state) do
    send(state.parent, {:candidate_guidance, guidance})
    open(state, model)
  end

  def handle_call({:new_session, model, _cwd, _mcp, guidance, _timeout}, _, state) do
    send(state.parent, {:new_session_guidance, guidance})
    open(state, model)
  end

  def handle_call({:apply_model, sid, model, :infinity}, _, state),
    do: {:reply, :ok, %{state | models: Map.replace!(state.models, sid, model)}}

  def handle_call({:current_model, sid}, _, state),
    do: {:reply, Map.fetch(state.models, sid), state}

  def handle_call({:knows_session?, sid}, _, state),
    do: {:reply, Map.has_key?(state.models, sid), state}

  def handle_call({:current_model_label, _sid}, _, state), do: {:reply, nil, state}
  def handle_call({:fast_status, _sid}, _, state), do: {:reply, {:error, :unsupported}, state}

  def handle_call({:close_session, sid, _opts}, _, state),
    do: {:reply, :ok, %{state | models: Map.delete(state.models, sid)}}

  def handle_call({:prompt, sid, payload, opts}, _, state) do
    :ok = Keyword.fetch!(opts, :trace_dispatch).(4242)
    send(state.parent, {:adapter_input, sid, payload, Keyword.keys(opts)})
    {:reply, {:ok, %{text: "fixture answer", stop_reason: "end_turn"}}, state}
  end

  defp open(state, model) do
    sid = "antigravity-fixture-#{state.next}"

    {:reply, {:ok, sid},
     %{state | models: Map.put(state.models, sid, model), next: state.next + 1}}
  end
end

defmodule GuardAntigravitySwitch do
  import ExUnit.Assertions

  alias Tightbeam.{Gateway, Identity, Ledger, Model, ModelCatalog, Org, Projection}
  alias Tightbeam.GatewayTurnFixture.CoordinatorStub

  @user "agy-fixture-user"
  @host "worker"
  @model "gemini-4-neon"

  def run do
    Tightbeam.GuardGatewayFixture.run!(fn %{base: base, db: db, config: config} ->
      for {key, value} <- [
            antigravity_interactive: true,
            antigravity_cli: "/provisioned/agy",
            antigravity_native_home: "/provisioned/native",
            advertised_url: "http://127.0.0.1:4321"
          ],
          do: Application.put_env(:tightbeam, key, value)

      # A satellite placement: the Antigravity readiness probe runs through the
      # injected shell below rather than against a pinned local binary.
      {:ok, _} =
        Tightbeam.Placement.register_host(db, @host, %{
          ssh: @host,
          base_dir: "/remote/tb",
          cli_bin: nil
        })

      {:ok, []} =
        Tightbeam.DB.query(db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES (?1,0,1)", [
          @user
        ])

      {:ok, lane_registry} = Registry.start_link(keys: :unique, name: Tightbeam.LaneRegistry)
      {:ok, tasks} = Task.Supervisor.start_link(name: Tightbeam.TurnTaskSupervisor)
      {:ok, lane} = GenServer.start_link(GuardAntigravitySwitchDoorbell, self())
      {:ok, adapter} = GenServer.start_link(GuardAntigravitySwitchAdapter, self())
      {:ok, coordinator} = CoordinatorStub.start_link(adapter)

      {:ok, catalog} =
        ModelCatalog.start_link(
          base_dir: base,
          db: db,
          hosts: fn -> %{} end,
          credential_status: fn _ -> flunk("unexpected credential probe") end,
          credential_kind: fn _ -> flunk("unexpected credential-kind probe") end,
          sh: fn _ -> flunk("unexpected catalog shell") end,
          claude_fetch: fn _, _ -> flunk("unexpected catalog fetch") end
        )

      try do
        # Synthetic catalog truth only; no provider is consulted.
        Tightbeam.GuardGatewayFixture.seed_catalog!(catalog, fn state ->
          now = state.now.()

          cache = fn family, provider ->
            %{
              entries: [
                %{
                  family: family,
                  context: nil,
                  display_name: family,
                  name: family,
                  efforts: [],
                  max_input_tokens: 200_000,
                  capabilities: %{},
                  provider: provider
                }
              ],
              derived_at: now,
              attempted_at: now,
              reason: nil,
              refreshing: true
            }
          end

          %{
            state
            | hosts: fn ->
                %{
                  "testhost" => %{base_dir: base, ssh: nil},
                  @host => %{base_dir: "/remote/tb", ssh: @host}
                }
              end,
              entries: %{
                {@host, "antigravity"} => cache.(@model, :antigravity),
                {@host, "claude"} => cache.("claude-sonnet-5", :anthropic)
              }
          }
        end)

        # Target helper actions return JSON; file transfers have no stdout.
        parent = self()

        sh = fn argv ->
          cond do
            "'probe'" in argv ->
              {~s({"version":"1.5.21"}), 0}

            "'project_intent_hook'" in argv ->
              assert hd(argv) == "ssh"
              assert @host in argv

              request =
                argv
                |> List.last()
                |> String.trim_leading("'")
                |> String.trim_trailing("'")
                |> String.replace("'\\''", "'")
                |> JSON.decode!()

              assert %{
                       "cwd" => cwd,
                       "hook" => %{
                         "PreInvocation" => [%{"type" => "command", "command" => command}]
                       }
                     } = request

              assert String.starts_with?(command, "python3 -I -c ")
              assert command =~ "intent.md"
              assert command =~ JSON.encode!(cwd)
              send(parent, {:intent_hook_projected, cwd})
              {"{}", 0}

            true ->
              {"", 0}
          end
        end

        config =
          Map.merge(config, %{
            default_harness: :claude,
            default_model: Model.new("claude-sonnet-5"),
            port: 4_321,
            lane_manager: lane,
            credential_status: fn _ -> :onboarded end,
            credential_kind: fn _ -> :subscription end,
            patch_adapter: fn _, _ -> :ok end,
            sh: sh,
            sh_out: sh,
            harness_switch_context_enabled: false
          })

        prove_switch(base, db, config, tasks)
        prove_fresh(base, db, config)
      after
        Supervisor.stop(tasks)
        Supervisor.stop(lane_registry)
        GenServer.stop(catalog)
        GenServer.stop(coordinator)
        GenServer.stop(adapter)
        GenServer.stop(lane)
      end
    end)
  end

  # An existing Claude session with delivered history switches to Antigravity.
  defp prove_switch(base, db, config, tasks) do
    key = "claude-to-antigravity"
    create(db, key, "claude", "anthropic", Model.new("claude-sonnet-5"))

    prior = enqueue(db, key, "PRIOR-CLAUDE-HISTORY-MARKER")
    assert {:ok, turn} = Ledger.claim_next(db, key, "source")
    assert turn.message_id == prior.id
    assert :ok = Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)

    {:ok, lane} =
      Tightbeam.SessionLane.start_link(
        session_key: key,
        db: db,
        task_sup: tasks,
        runner: fn _turn -> flunk("reserved lane must not claim") end,
        settlement_reservation: make_ref()
      )

    try do
      assert %{ok: true} =
               Gateway.handlers(config)["tune"].(%{
                 origin: "user:#{@user}",
                 session_key: key,
                 params: %{setting: "set_harness", harness: "antigravity", model: @model}
               })
    after
      GenServer.stop(lane)
    end

    assert %{harness: "antigravity", provider: "antigravity"} = session = Org.get(db, key)
    revision = session.identity_revision || Identity.live_revision!(base)
    identity = Identity.snapshot_at!(base, revision, "default", :antigravity).guidance

    workdir = Tightbeam.Placement.host_workdir_path(%{base_dir: "/remote/tb"}, key)
    assert_receive {:intent_hook_projected, ^workdir}, 1_000
    assert_receive {:candidate_guidance, guidance}, 1_000
    assert String.starts_with?(guidance, identity)
    assert guidance =~ "## Cross-harness handoff from durable session records"
    assert guidance =~ "PRIOR-CLAUDE-HISTORY-MARKER"

    destination = Org.current_pointer(db, key).harness_session_id
    next = enqueue(db, key, "FIRST-ANTIGRAVITY-TURN")
    payload = run_turn(db, key, destination, next, config)
    assert payload =~ "FIRST-ANTIGRAVITY-TURN"
  end

  # A fresh Antigravity session's first turn opens a session with its identity.
  defp prove_fresh(base, db, config) do
    key = "fresh-antigravity"
    create(db, key, "antigravity", "antigravity", Model.new(@model))
    identity = Identity.snapshot_at!(base, Identity.live_revision!(base), "default", :antigravity)

    message = enqueue(db, key, "FRESH-ANTIGRAVITY-TURN")
    assert {:ok, turn} = Ledger.claim_next(db, key, "adapter-fixture")
    assert turn.message_id == message.id
    result = runner(config).(Map.put(turn, :session_key, key))

    workdir = Tightbeam.Placement.host_workdir_path(%{base_dir: "/remote/tb"}, key)
    assert_receive {:intent_hook_projected, ^workdir}, 1_000
    assert_receive {:new_session_guidance, guidance}, 1_000
    assert String.starts_with?(guidance, identity.guidance)

    sid = Org.current_pointer(db, key).harness_session_id
    assert_receive {:adapter_input, ^sid, payload, _opts}, 1_000
    assert payload =~ "FRESH-ANTIGRAVITY-TURN"
    assert {:ok, %{record_in_txn: record}} = result
    assert :ok = Tightbeam.GatewayTurnFixture.commit_success!(db, turn, record)
  end

  defp create(db, key, harness, provider, model) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: @user,
      origin: "user:#{@user}",
      archetype: "default",
      host: @host,
      harness: harness,
      provider: provider,
      model: model
    })
  end

  defp enqueue(db, key, content) do
    {:appended, message} =
      Projection.append(db, %{
        session_key: key,
        role: "user",
        sender: "user:#{@user}",
        content: content,
        attachments: []
      })

    assert {:ok, _} =
             Ledger.enqueue(db, %{
               session_key: key,
               message_id: message.id,
               origin: "user:#{@user}",
               prompt: content
             })

    message
  end

  defp run_turn(db, key, sid, message, config) do
    assert {:ok, turn} = Ledger.claim_next(db, key, "adapter-fixture")
    assert turn.message_id == message.id
    result = runner(config).(Map.put(turn, :session_key, key))
    assert_receive {:adapter_input, ^sid, payload, opts}, 1_000
    # The removed per-prompt identity gate read this digest at dispatch.
    refute Keyword.has_key?(opts, :served_identity_digest)
    assert {:ok, %{record_in_txn: record}} = result
    assert :ok = Tightbeam.GatewayTurnFixture.commit_success!(db, turn, record)
    payload
  end

  defp runner(config) do
    {Tightbeam.LaneManager, opts} =
      Gateway.children(config) |> List.keyfind(Tightbeam.LaneManager, 0)

    Keyword.fetch!(opts, :runner)
  end
end

GuardAntigravitySwitch.run()
IO.puts("guarded-gateway-antigravity-switch: ok")
