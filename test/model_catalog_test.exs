defmodule Tightbeam.ModelCatalogTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{
    Archetypes,
    ErrorDiagnostic,
    Gateway,
    Model,
    ModelCatalog,
    Placement,
    Unroutable
  }

  alias Tightbeam.Harness.Support

  @fixtures Path.join(__DIR__, "fixtures/model_catalog")
  @host "testhost"
  @claude_secret "sk-ant-api03-NEVER-ON-A-COMMAND-LINE"
  @codex_secret "ey-codex-access-NEVER-ON-A-COMMAND-LINE"

  setup do
    base_dir = Path.join(System.tmp_dir!(), "model-catalog-#{System.unique_integer([:positive])}")
    db = :"model_catalog_db_#{System.unique_integer([:positive])}"
    start_supervised!({Tightbeam.DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    token_dir = Path.join([base_dir, "homes", @host, "claude"])
    File.mkdir_p!(token_dir)

    File.write!(
      Path.join(token_dir, ".credentials.json"),
      ~s({"claudeAiOauth":{"accessToken":"fixture-token"}})
    )

    claude_json = fixture_body("claude_models.jsonc")
    claude_detail_json = fixture_body("claude_model_detail.jsonc")
    codex_json = fixture_body("codex_models.jsonc")

    claude_fetch = fn
      "/v1/models?limit=100", _headers ->
        {:ok, claude_json}

      "/v1/models/claude-haiku-4-5-20251001", _headers ->
        {:ok, claude_detail_json}
    end

    # Codex has no local-file path any more: on every host the catalog is one
    # HTTPS call the host itself makes, so the seam is the runner, not a reader.
    codex_sh = fn _command -> catalog_reply(codex_json) end

    on_exit(fn ->
      File.rm_rf!(base_dir)
      :persistent_term.erase(Archetypes)
    end)

    %{
      base_dir: base_dir,
      db: db,
      claude_fetch: claude_fetch,
      codex_json: codex_json,
      codex_sh: codex_sh
    }
  end

  test "cached reads return while host refresh waits for the database", ctx do
    parent = self()

    hosts = fn ->
      send(parent, {:reading_hosts, self()})
      Placement.hosts(ctx.base_dir, ctx.db)
    end

    catalog = start_catalog(ctx, hosts: hosts)
    await_fresh(catalog, "claude")
    {cached, :fresh} = ModelCatalog.get(@host, "claude", catalog)
    assert cached != []

    await(fn ->
      state = :sys.get_state(catalog)

      state.background == nil and
        Enum.all?(state.entries, fn {_key, cache} -> not cache.refreshing end)
    end)

    blocker =
      Task.async(fn ->
        Tightbeam.DB.transaction(ctx.db, fn _txn ->
          send(parent, {:database_held, self()})

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive {:database_held, database_owner}

    try do
      # Discard host reads from initial derivation before starting the stalled pass.
      drain_host_reads()
      send(Process.whereis(catalog), :refresh_due)
      assert_receive {:reading_hosts, _worker}, 2_000

      {elapsed, result} = :timer.tc(fn -> ModelCatalog.get(@host, "claude", catalog) end)
      assert result == {cached, :fresh}
      assert elapsed < 250_000
      assert ModelCatalog.get(catalog)[{@host, "claude"}] == cached
    after
      send(database_owner, :release)
    end

    assert {:ok, :ok} = Task.await(blocker)
  end

  test "background refresh failure preserves cached entries", ctx do
    {:ok, mode} = Agent.start_link(fn -> :normal end)
    on_exit(fn -> if Process.alive?(mode), do: Agent.stop(mode) end)
    parent = self()

    hosts = fn ->
      if Agent.get(mode, & &1) == :fail do
        send(parent, :refresh_failed)
        exit(:host_discovery_failed)
      end

      Placement.hosts(ctx.base_dir, ctx.db)
    end

    catalog = start_catalog(ctx, hosts: hosts)
    await_fresh(catalog, "claude")
    {cached, :fresh} = ModelCatalog.get(@host, "claude", catalog)
    pid = Process.whereis(catalog)
    Agent.update(mode, fn _ -> :fail end)
    send(pid, :refresh_due)
    assert_receive :refresh_failed, 2_000
    await(fn -> :sys.get_state(pid).background == nil end)
    assert Process.whereis(catalog) == pid
    assert ModelCatalog.get(@host, "claude", catalog) == {cached, :fresh}
    Agent.update(mode, fn _ -> :normal end)
  end

  test "credential transition invalidates while background refresh is stalled", ctx do
    parent = self()
    {:ok, mode} = Agent.start_link(fn -> :normal end)
    on_exit(fn -> if Process.alive?(mode), do: Agent.stop(mode) end)

    hosts = fn ->
      if Agent.get(mode, & &1) == :block do
        send(parent, {:refresh_blocked, self()})

        receive do
          :release -> :ok
        end
      end

      Placement.hosts(ctx.base_dir, ctx.db)
    end

    catalog = start_catalog(ctx, hosts: hosts)
    await_fresh(catalog, "claude")
    pid = Process.whereis(catalog)
    Agent.update(mode, fn _ -> :block end)
    send(pid, :refresh_due)
    assert_receive {:refresh_blocked, worker}, 2_000
    ModelCatalog.credential_transition(@host, :anthropic, 1, catalog)

    assert {[], {:unavailable, :credential_transition_pending}} =
             ModelCatalog.get(@host, "claude", catalog)

    send(worker, :release)

    # A second background job has started, so the old snapshot has completed.
    assert_receive {:refresh_blocked, next_worker}, 2_000
    assert :sys.get_state(pid).entries[{@host, "claude"}].entries == []
    Agent.update(mode, fn _ -> :normal end)
    send(next_worker, :release)
  end

  test "failed credential transition retries after the TTL without restarting", ctx do
    catalog = start_catalog(ctx, ttl_ms: 200)
    await_fresh(catalog, "claude")
    pid = Process.whereis(catalog)
    fact_id = credential_fact(ctx.db, @host, :anthropic)
    parent = self()

    blocker =
      Task.async(fn ->
        Tightbeam.DB.transaction(ctx.db, fn _txn ->
          send(parent, {:database_held, self()})

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive {:database_held, database_owner}

    try do
      ModelCatalog.credential_transition(@host, :anthropic, fact_id, catalog)

      await(fn ->
        case :sys.get_state(pid).background do
          {_, _, {:cast, {:credential_transition, _, _, ^fact_id}}, _, _} -> true
          _ -> false
        end
      end)

      {worker, _, _, _, _} = :sys.get_state(pid).background
      ref = Process.monitor(worker)

      log =
        capture_log(fn ->
          Process.exit(worker, :kill)
          assert_receive {:DOWN, ^ref, :process, ^worker, :killed}

          await(fn ->
            case :sys.get_state(pid).background do
              {^worker, _, _, _, _} -> false
              _ -> true
            end
          end)
        end)

      assert log =~ "model catalog background work failed: :killed"

      assert :sys.get_state(pid).entries[{@host, "claude"}].reason ==
               :credential_transition_pending
    after
      send(database_owner, :release)
    end

    assert {:ok, :ok} = Task.await(blocker)
    await_fresh(catalog, "claude")
    assert Process.whereis(catalog) == pid
    assert :sys.get_state(pid).versions[{@host, "claude"}] >= 2
  end

  test "refresh tick kills overdue work and resumes queued refreshes", ctx do
    {:ok, clock} = Agent.start_link(fn -> 0 end)
    {:ok, mode} = Agent.start_link(fn -> :normal end)

    on_exit(fn ->
      for agent <- [clock, mode], Process.alive?(agent), do: Agent.stop(agent)
    end)

    parent = self()

    hosts = fn ->
      if Agent.get(mode, & &1) == :block do
        send(parent, {:refresh_blocked, self()})

        receive do
          :release -> :ok
        end
      end

      Placement.hosts(ctx.base_dir, ctx.db)
    end

    catalog =
      start_catalog(ctx, hosts: hosts, ttl_ms: 60_000, now: fn -> Agent.get(clock, & &1) end)

    await_fresh(catalog, "claude")
    pid = Process.whereis(catalog)
    {cached, :fresh} = ModelCatalog.get(@host, "claude", catalog)
    Agent.update(mode, fn _ -> :block end)
    send(pid, :refresh_due)
    assert_receive {:refresh_blocked, worker}, 2_000
    ref = Process.monitor(worker)
    Agent.update(mode, fn _ -> :normal end)

    # A tick at the TTL boundary must leave the job running.
    Agent.update(clock, fn _ -> 60_000 end)
    send(pid, :refresh_tick)
    :sys.get_state(pid)
    assert Process.alive?(worker)

    log =
      capture_log(fn ->
        Agent.update(clock, fn _ -> 60_001 end)
        send(pid, :refresh_tick)
        assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, 2_000
        await_fresh(catalog, "claude")
      end)

    assert log =~ "model catalog background work failed: :killed"
    assert ModelCatalog.get(@host, "claude", catalog) == {cached, :fresh}
    assert Process.whereis(catalog) == pid
  end

  test "stray messages log once without starting background work", ctx do
    catalog = start_catalog(ctx)
    await_fresh(catalog, "claude")
    pid = Process.whereis(catalog)

    await(fn ->
      state = :sys.get_state(pid)

      state.background == nil and
        Enum.all?(state.entries, fn {_, cache} -> not cache.refreshing end)
    end)

    before = :sys.get_state(pid)

    log =
      capture_log([colors: [enabled: false]], fn ->
        send(pid, {:stray, :message})
        assert :sys.get_state(pid) == before
      end)

    assert log =~ "model catalog ignored unexpected message: {:stray, :message}"
    assert length(String.split(String.trim(log), "\n")) == 1
  end

  defp drain_host_reads do
    receive do
      {:reading_hosts, _} -> drain_host_reads()
    after
      0 -> :ok
    end
  end

  test "derives consumed Claude and Codex fields from provider captures", ctx do
    catalog = start_catalog(ctx)
    await_fresh(catalog, "claude")
    await_fresh(catalog, "codex")

    {claude, :fresh} = ModelCatalog.get(@host, "claude", catalog)
    {codex, :fresh} = ModelCatalog.get(@host, "codex", catalog)

    opus = Enum.find(claude, &(&1.family == "claude-opus-5"))
    assert opus.display_name == "Claude Opus 5"
    assert opus.max_input_tokens == 1_000_000
    assert opus.context == nil
    assert MapSet.new(opus.efforts) == MapSet.new(["low", "medium", "high", "xhigh", "max"])

    # ONE entry per vendor model. The effort tiers are a PROPERTY of the entry,
    # not five identities — an identity is a family and a context variant.
    assert Enum.map(codex, & &1.family) == ["gpt-5.6-sol"]

    codex_sol = Enum.find(codex, &(&1.family == "gpt-5.6-sol"))
    assert codex_sol.display_name == "GPT-5.6-Sol"
    assert codex_sol.max_input_tokens == 272_000
    assert codex_sol.efforts == ["low", "medium", "high", "xhigh", "max", "ultra"]

    assert get_in(codex_sol.capabilities, [
             "supported_reasoning_levels",
             Access.at(1),
             "effort"
           ]) ==
             "medium"

    refute Enum.any?(claude ++ codex, &(&1.context != nil))
  end

  test "an expired Claude subscription has no API catalog and leaves other harnesses ready",
       ctx do
    credential_path =
      Path.join([ctx.base_dir, "homes", @host, "claude", ".credentials.json"])

    File.write!(
      credential_path,
      ~s({"claudeAiOauth":{"accessToken":"expired-fixture","refreshToken":"refresh-fixture","expiresAt":0}})
    )

    parent = self()

    sh = fn command ->
      if claude_probe?(command), do: send(parent, :unexpected_claude_catalog_probe)
      catalog_reply(ctx.codex_json)
    end

    catalog = start_catalog(ctx, claude_fetch: nil, sh: sh)
    expected = {[], {:unavailable, :subscription_catalog_unavailable}}
    await(fn -> ModelCatalog.get(@host, "claude", catalog) == expected end)
    await_fresh(catalog, "codex")

    refute_received :unexpected_claude_catalog_probe
  end

  test "an unavailable credential status never becomes missing or a fresh catalog", ctx do
    detail = %{host: @host, provider: :anthropic, reason: :timeout}

    catalog =
      start_catalog(ctx,
        credential_status: fn
          :anthropic -> {:unavailable, detail}
          _provider -> :onboarded
        end
      )

    await(fn ->
      match?(
        {[], {:unavailable, {:credential_status_unavailable, ^detail}}},
        ModelCatalog.get(@host, "claude", catalog)
      )
    end)

    assert {[], {:unavailable, {:credential_status_unavailable, ^detail}}} =
             ModelCatalog.get(@host, "claude", catalog)
  end

  test "Pi terminal 401 records the failed opencode-go provider key", ctx do
    sh = fn command ->
      script = Enum.join(command, " ")

      if String.contains?(script, "pi.dev/api/models/providers/opencode-go") do
        catalog_reply(~s({"detail":"fixture rejected"}), 401)
      else
        ctx.codex_sh.(command)
      end
    end

    catalog =
      start_catalog(ctx,
        sh: sh,
        credential_status: fn
          :opencode_go -> :onboarded
          :local_openai -> {:needs_onboarding, :missing}
          _provider -> :onboarded
        end
      )

    await(fn ->
      match?(
        {[], {:unavailable, {:terminal_credential_failure, _incident_id}}},
        ModelCatalog.get(@host, "pi", catalog)
      )
    end)

    assert %{id: incident_id, provider: "opencode_go"} =
             Tightbeam.TerminalCredentialFailure.get_open(ctx.db, @host, "pi")

    assert Tightbeam.TerminalCredentialFailure.statement(ctx.db, incident_id) =~
             "tightbeam onboard opencode-go --api-key"
  end

  test "Pi terminal 401 records the failed named local provider key", ctx do
    mode =
      start_supervised!(%{
        id: unique_name(:pi_named_local_recovery_mode),
        start: {Agent, :start_link, [fn -> :terminal end]}
      })

    attempts = :counters.new(1, [])

    File.mkdir_p!(Tightbeam.LocalOpenAi.Providers.providers_dir(ctx.base_dir))

    File.write!(
      Tightbeam.LocalOpenAi.Providers.provider_path(ctx.base_dir, "spark"),
      JSON.encode!(%{
        "name" => "spark",
        "type" => "local-openai",
        "endpoint" => "https://spark.example/v1"
      })
    )

    sh = fn command ->
      script = Enum.join(command, " ")

      if String.contains?(script, "spark.example/v1/models") do
        :counters.add(attempts, 1, 1)

        case Agent.get(mode, & &1) do
          :terminal -> catalog_reply(~s({"detail":"fixture rejected"}), 401)
          :recovered -> catalog_reply(~s({"data":[{"id":"qwen3.5-35b"}]}))
        end
      else
        ctx.codex_sh.(command)
      end
    end

    catalog =
      start_catalog(ctx,
        sh: sh,
        credential_status: fn
          :opencode_go -> {:needs_onboarding, :missing}
          :local_openai -> :onboarded
          _provider -> :onboarded
        end
      )

    await(fn ->
      match?(
        {[], {:unavailable, {:terminal_credential_failure, _incident_id}}},
        ModelCatalog.get(@host, "pi", catalog)
      )
    end)

    assert %{id: incident_id, provider: "spark"} =
             Tightbeam.TerminalCredentialFailure.get_open(ctx.db, @host, "pi")

    assert Tightbeam.TerminalCredentialFailure.statement(ctx.db, incident_id) =~
             "tightbeam onboard local-openai --endpoint <endpoint-url> --name spark"

    assert :counters.get(attempts, 1) == 1

    fact_id = credential_fact(ctx.db, @host, :local_openai)
    Agent.update(mode, fn _ -> :recovered end)
    assert :ok = ModelCatalog.credential_transition(@host, :local_openai, fact_id, catalog)

    await(fn -> match?({[_ | _], :fresh}, ModelCatalog.get(@host, "pi", catalog)) end)

    assert :counters.get(attempts, 1) == 2
    refute Tightbeam.TerminalCredentialFailure.open?(ctx.db, @host, "pi")
  end

  test "startup loads a durable terminal incident before the exact provider task", ctx do
    parent = self()

    assert {:opened, _incident} =
             Tightbeam.TerminalCredentialFailure.open(ctx.db, %{
               host: @host,
               harness: "codex",
               provider: "openai",
               correlation_id: "startup-suppression",
               source_kind: "catalog-final-401",
               principal: "process:tightbeam/model-catalog"
             })

    catalog =
      start_catalog(ctx,
        sh: fn command ->
          if codex_catalog_command?(command) do
            send(parent, {:codex_provider_task, command})
          end

          ctx.codex_sh.(command)
        end
      )

    await(fn ->
      match?(
        {[], {:unavailable, {:terminal_credential_failure, _incident_id}}},
        ModelCatalog.get(@host, "codex", catalog)
      )
    end)

    refute_receive {:codex_provider_task, _command}, 50
  end

  test "final 401 records no provider body and suppresses read and force storms", ctx do
    attempts = :counters.new(1, [])
    fixture_token = "ey-fixture-terminal-token"
    fixture_path = "/tmp/fixture-secret-credential.json"
    fixture_account = "acct_fixture_private"

    raw_body =
      JSON.encode!(%{
        error: "invalid bearer #{fixture_token}",
        path: fixture_path,
        account: fixture_account
      })

    log =
      capture_log(fn ->
        catalog =
          start_catalog(ctx,
            sh: fn command ->
              if codex_catalog_command?(command) do
                :counters.add(attempts, 1, 1)
                catalog_reply(raw_body, 401)
              else
                ctx.codex_sh.(command)
              end
            end
          )

        await(fn ->
          match?(
            {[], {:unavailable, {:terminal_credential_failure, _incident_id}}},
            ModelCatalog.get(@host, "codex", catalog)
          )
        end)

        # Two reads: the 401, then the 401 that follows Codex's renewal attempt.
        assert :counters.get(attempts, 1) == 2

        # The catalog has no count threshold: any read, concurrent read or force
        # after the terminal answer that reached the provider would show as a
        # second attempt. A few hundred of each proves that; ten thousand only
        # measured how fast the runner drains the mailbox.
        Enum.each(1..200, fn _ ->
          assert match?(
                   {[], {:unavailable, {:terminal_credential_failure, _incident_id}}},
                   ModelCatalog.get(@host, "codex", catalog)
                 )
        end)

        1..256
        |> Task.async_stream(
          fn _ -> ModelCatalog.get(@host, "codex", catalog) end,
          max_concurrency: 32,
          ordered: false,
          timeout: :infinity
        )
        |> Enum.each(fn
          {:ok, {[], {:unavailable, {:terminal_credential_failure, _incident_id}}}} -> :ok
        end)

        Enum.each(1..200, fn _ ->
          ModelCatalog.credential_present(@host, :openai, catalog)
        end)

        # Check-side barrier for the casts above; see test/support/test_case.ex.
        _state_after_casts = :sys.get_state(catalog, 60_000)
        assert :counters.get(attempts, 1) == 2
      end)

    for forbidden <- [raw_body, fixture_token, fixture_path, fixture_account] do
      refute log =~ forbidden

      for table <- ~w(
            terminal_credential_incidents terminal_credential_observations
            terminal_credential_redirects terminal_credential_deliveries
            condition_facts lifecycle_events messages
          ) do
        assert {:ok, rows} = Tightbeam.DB.query(ctx.db, "SELECT * FROM #{table}")
        refute inspect(rows) =~ forbidden
      end
    end
  end

  test "a terminal persistence failure fails closed without starting another provider task",
       ctx do
    forbidden = "fixture-db-path-and-statement"

    for {terminal_open, summary} <- [
          {fn _db, _input -> raise forbidden end, "error RuntimeError: exception raised"},
          {fn _db, _input -> throw({:closed, forbidden}) end, "throw closed: connection closed"}
        ] do
      attempts = :counters.new(1, [])

      log =
        capture_log(fn ->
          catalog =
            start_catalog(ctx,
              sh: fn command ->
                if codex_catalog_command?(command) do
                  :counters.add(attempts, 1, 1)
                  catalog_reply(~s({"detail":"fixture rejected"}), 401)
                else
                  ctx.codex_sh.(command)
                end
              end,
              terminal_open: terminal_open
            )

          await(fn ->
            ModelCatalog.get(@host, "codex", catalog) ==
              {[], {:unavailable, :terminal_credential_persistence_failed}}
          end)

          # Two reads: the 401, then the 401 that follows Codex's renewal attempt.
          assert :counters.get(attempts, 1) == 2

          Enum.each(1..1_000, fn _ ->
            assert ModelCatalog.get(@host, "codex", catalog) ==
                     {[], {:unavailable, :terminal_credential_persistence_failed}}

            ModelCatalog.credential_present(@host, :openai, catalog)
          end)

          _state_after_casts = :sys.get_state(catalog, 60_000)
          assert :counters.get(attempts, 1) == 2
        end)

      refute log =~ forbidden
      assert log =~ "terminal credential persistence failure: #{summary}"
    end
  end

  test "a catalog call reports an unexpected exit without exposing call data" do
    private = "private-catalog-call-data"

    log =
      capture_log(fn ->
        server =
          spawn(fn ->
            receive do
              {:"$gen_call", _from, {:get, {^private, "codex"}}} -> exit({:shutdown, private})
            end
          end)

        assert {[], {:unavailable, :catalog_not_started}} =
                 ModelCatalog.get(private, "codex", server)
      end)

    assert log =~ "model catalog request failed: exit shutdown: process shut down"
    refute log =~ private

    absent_log =
      capture_log(fn ->
        assert %{} == ModelCatalog.get(unique_name(:absent_catalog))
      end)

    refute absent_log =~ "model catalog request failed"
  end

  test "one newer credential fact runs recovery and publishes before routing resumes", ctx do
    mode =
      start_supervised!(%{
        id: unique_name(:terminal_recovery_mode),
        start: {Agent, :start_link, [fn -> :terminal end]}
      })

    attempts = :counters.new(1, [])

    sh = fn command ->
      if codex_catalog_command?(command) do
        :counters.add(attempts, 1, 1)

        case Agent.get(mode, & &1) do
          :terminal -> catalog_reply(~s({"detail":"fixture rejected"}), 401)
          :recovered -> ctx.codex_sh.(command)
        end
      else
        ctx.codex_sh.(command)
      end
    end

    catalog = start_catalog(ctx, sh: sh)

    await(fn ->
      match?(
        {[], {:unavailable, {:terminal_credential_failure, _incident_id}}},
        ModelCatalog.get(@host, "codex", catalog)
      )
    end)

    # Two reads: the 401, then the 401 that follows Codex's renewal attempt.
    assert :counters.get(attempts, 1) == 2

    assert %{id: incident_id} =
             Tightbeam.TerminalCredentialFailure.get_open(ctx.db, @host, "codex")

    fact_id = credential_fact(ctx.db, @host, :openai)
    Agent.update(mode, fn _ -> :recovered end)
    assert :ok = ModelCatalog.credential_transition(@host, :openai, fact_id, catalog)

    await(fn ->
      match?({[_ | _], :fresh}, ModelCatalog.get(@host, "codex", catalog))
    end)

    assert :counters.get(attempts, 1) == 3
    refute Tightbeam.TerminalCredentialFailure.open?(ctx.db, @host, "codex")
    assert Tightbeam.TerminalCredentialFailure.views(ctx.db) == []

    restoration_scope = Tightbeam.TerminalCredentialFailure.scope(@host, "codex")

    assert {:ok,
            [
              [
                "resolved",
                ^fact_id,
                "catalog-terminal-credential-restored",
                ^restoration_scope,
                ^incident_id,
                ^fact_id,
                1
              ]
            ]} =
             Tightbeam.DB.query(
               ctx.db,
               """
               SELECT i.state,i.consumedFactId,f.kind,f.scope,o.incidentId,o.factId,
                      i.resolutionFactId <> i.consumedFactId
               FROM terminal_credential_incidents i
               JOIN condition_facts f ON f.id=i.resolutionFactId
               JOIN terminal_credential_observations o
                 ON o.incidentId=i.id AND o.kind='resolution'
               WHERE i.id=?1
               """,
               [incident_id]
             )
  end

  # THE DEFECT, at the catalog. Anthropic spells a context-window variant
  # `claude-fable-5[1m]`; Tightbeam used to spell a reasoning level the same
  # way. The catalog read the vendor's bracket as ours — it stripped `[1m]`,
  # discarded that it existed, and re-attached our five effort levels — so the
  # 1M-context model silently ceased to exist and no operator could ask for it.
  test "a vendor context variant is its own model, with our efforts attached to it", ctx do
    fetch = fn "/v1/models?limit=100", _headers ->
      {:ok,
       JSON.encode!(%{
         "data" => [
           context_variant_model("claude-fable-5"),
           context_variant_model("claude-fable-5[1m]")
         ]
       })}
    end

    catalog = start_catalog(ctx, claude_fetch: fetch)
    await_fresh(catalog, "claude")
    {claude, :fresh} = ModelCatalog.get(@host, "claude", catalog)

    assert Enum.map(claude, &{&1.family, &1.context}) == [
             {"claude-fable-5", nil},
             {"claude-fable-5", "1m"}
           ]

    # The context variant carries OUR efforts, and `1m` is not one of them.
    wide = Enum.find(claude, &(&1.context == "1m"))
    assert MapSet.new(wide.efforts) == MapSet.new(["low", "high"])

    assert {:ok, %{entry: %{context: "1m"}}} =
             ModelCatalog.route(
               @host,
               "claude",
               Model.new("claude-fable-5", context: "1m", effort: "high"),
               catalog
             )

    # …and it is a DIFFERENT model from the default-window one, not a synonym.
    assert {:ok, %{entry: %{context: nil}}} =
             ModelCatalog.route(
               @host,
               "claude",
               Model.new("claude-fable-5", effort: "high"),
               catalog
             )

    # A context variant asked for as an EFFORT is a tier the model does not
    # offer, not a model that does not exist.
    assert {:error, %Unroutable{cause: :effort_not_offered}} =
             ModelCatalog.route(
               @host,
               "claude",
               Model.new("claude-fable-5", effort: "1m"),
               catalog
             )
  end

  defp context_variant_model(id) do
    %{
      "type" => "model",
      "id" => id,
      "display_name" => "Claude Fable 5",
      "max_input_tokens" => 1_000_000,
      "capabilities" => %{
        "effort" => %{
          "supported" => true,
          "low" => %{"supported" => true},
          "high" => %{"supported" => true}
        }
      }
    }
  end

  test "fills a summary row from the captured Claude detail body", ctx do
    summary =
      "claude_models.jsonc"
      |> fixture_json()
      |> Map.fetch!("data")
      |> Enum.find(&(&1["id"] == "claude-haiku-4-5-20251001"))
      |> Map.delete("capabilities")

    list_body = JSON.encode!(%{"data" => [summary]})
    detail_body = fixture_body("claude_model_detail.jsonc")

    claude_fetch = fn
      "/v1/models?limit=100", _headers -> {:ok, list_body}
      "/v1/models/claude-haiku-4-5-20251001", _headers -> {:ok, detail_body}
    end

    catalog = start_catalog(ctx, claude_fetch: claude_fetch)
    await_fresh(catalog, "claude")

    assert {[%{family: "claude-haiku-4-5-20251001", context: nil} = entry], :fresh} =
             ModelCatalog.get(@host, "claude", catalog)

    assert entry.display_name == "Claude Haiku 4.5"
    assert entry.max_input_tokens == 200_000
    assert get_in(entry.capabilities, ["thinking", "supported"])
  end

  test "shipped Claude metadata agrees with the captured catalog and public Haiku specs", ctx do
    start_supervised!({Tightbeam.KnownModels, base_dir: ctx.base_dir})
    # The retained capture predates these models. Add synthetic rows using the
    # documented context window and efforts, without claiming account evidence.
    documented =
      for id <-
            ~w(claude-haiku-5-5 claude-fable-5-2 claude-opus-5-6 claude-opus-5-5 claude-sonnet-5-6 claude-sonnet-5-5) do
        %{
          "id" => id,
          "display_name" => id,
          "max_input_tokens" => 1_000_000,
          "capabilities" => %{
            "effort" =>
              Map.new(~w(low medium high xhigh max), &{&1, %{"supported" => true}})
              |> Map.put("supported", true)
          }
        }
      end

    capture = fixture_json("claude_models.jsonc")
    body = JSON.encode!(Map.update!(capture, "data", &(documented ++ &1)))
    catalog = start_catalog(ctx, claude_fetch: fn _, _ -> {:ok, body} end)
    await_fresh(catalog, "claude")

    shipped = Application.app_dir(:tightbeam, "priv/known-models-v1.json")
    {:ok, %{"claude" => models}} = shipped |> File.read!() |> Tightbeam.KnownModels.decode()

    for {id, metadata} <- models do
      model = Model.parse_ref(id)
      assert Tightbeam.KnownModels.lookup("claude", model) == metadata

      case ModelCatalog.entry(@host, "claude", model, catalog) do
        {%{max_input_tokens: tokens, efforts: efforts}, :fresh} ->
          assert %{"max_input_tokens" => ^tokens, "efforts" => shipped_efforts} = metadata
          assert MapSet.new(shipped_efforts) == MapSet.new(efforts)

        {nil, :fresh} ->
          assert %{"max_input_tokens" => nil, "efforts" => nil} = metadata
      end
    end
  end

  test "claude preserves every provider capability without imposing a tier allowlist", ctx do
    claude_json =
      JSON.encode!(%{
        data: [
          %{
            id: "claude-sort-test",
            display_name: "Claude Sort Test",
            max_input_tokens: 1_000_000,
            capabilities: %{
              effort: %{
                xhigh: %{supported: true},
                max: %{supported: true},
                low: %{supported: true},
                ultra: %{supported: true},
                high: %{supported: true},
                medium: %{supported: true}
              }
            }
          }
        ]
      })

    claude_fetch = fn "/v1/models?limit=100", _headers -> {:ok, claude_json} end

    catalog = start_catalog(ctx, claude_fetch: claude_fetch)
    await_fresh(catalog, "claude")

    {claude, :fresh} = ModelCatalog.get(@host, "claude", catalog)

    assert Enum.map(claude, & &1.family) == ["claude-sort-test"]

    assert Enum.sort(hd(claude).efforts) == [
             "high",
             "low",
             "max",
             "medium",
             "ultra",
             "xhigh"
           ]
  end

  # Regression: the live endpoint and captured fixture carry an aggregate `supported`
  # boolean beside the per-level maps. The parser once rejected the whole catalog as
  # :malformed_catalog on that provider field.
  test "claude effort parser accepts the live aggregate supported boolean", ctx do
    claude_json =
      JSON.encode!(%{
        data: [
          %{
            id: "claude-live-shape",
            display_name: "Claude Live Shape",
            max_input_tokens: 1_000_000,
            capabilities: %{
              effort: %{
                supported: true,
                low: %{supported: true},
                medium: %{supported: true},
                high: %{supported: false}
              }
            }
          }
        ]
      })

    claude_fetch = fn "/v1/models?limit=100", _headers -> {:ok, claude_json} end

    catalog = start_catalog(ctx, claude_fetch: claude_fetch)
    await_fresh(catalog, "claude")

    {claude, :fresh} = ModelCatalog.get(@host, "claude", catalog)

    assert Enum.map(claude, & &1.family) == ["claude-live-shape"]
    assert Enum.sort(hd(claude).efforts) == ["low", "medium"]
  end

  test "codex preserves provider-reported effort order without tier presentation logic", ctx do
    codex_json =
      JSON.encode!(%{
        models: [
          %{
            slug: "gpt-sort-test",
            display_name: "GPT Sort Test",
            supported_reasoning_levels: [
              %{effort: "mega"},
              %{effort: "xhigh"},
              %{effort: "max"},
              %{effort: "low"},
              %{effort: "ultra"},
              %{effort: "high"},
              %{effort: "medium"}
            ]
          }
        ]
      })

    catalog = start_catalog(ctx, sh: fn _command -> catalog_reply(codex_json) end)
    await_fresh(catalog, "codex")

    {codex, :fresh} = ModelCatalog.get(@host, "codex", catalog)

    assert Enum.map(codex, & &1.family) == ["gpt-sort-test"]

    assert hd(codex).efforts == [
             "mega",
             "xhigh",
             "max",
             "low",
             "ultra",
             "high",
             "medium"
           ]
  end

  test "mixed valid and malformed rows retain each provider's usable models", ctx do
    claude_valid = %{
      id: "claude-valid",
      display_name: "Claude Valid",
      max_input_tokens: 200_000,
      capabilities: %{effort: %{}}
    }

    codex_valid = %{
      slug: "gpt-valid",
      display_name: "GPT Valid",
      supported_reasoning_levels: []
    }

    claude_fetch = fn malformed ->
      fn "/v1/models?limit=100", _headers ->
        {:ok, JSON.encode!(%{data: [claude_valid, malformed]})}
      end
    end

    codex_sh = fn malformed ->
      fn _command -> catalog_reply(JSON.encode!(%{models: [codex_valid, malformed]})) end
    end

    for {label, harness, overrides} <- [
          {:claude_missing_id, "claude",
           [
             claude_fetch:
               claude_fetch.(%{
                 display_name: "Missing ID",
                 max_input_tokens: 200_000,
                 capabilities: %{effort: %{}}
               })
           ]},
          {:claude_missing_max_input_tokens, "claude",
           [
             claude_fetch:
               claude_fetch.(%{
                 id: "claude-missing-max-input-tokens",
                 display_name: "Missing Max Input Tokens",
                 capabilities: %{effort: %{}}
               })
           ]},
          {:claude_null_max_input_tokens, "claude",
           [
             claude_fetch:
               claude_fetch.(%{
                 id: "claude-null-max-input-tokens",
                 display_name: "Null Max Input Tokens",
                 max_input_tokens: nil,
                 capabilities: %{effort: %{}}
               })
           ]},
          {:codex_missing_slug, "codex",
           [
             sh:
               codex_sh.(%{
                 display_name: "Missing Slug",
                 supported_reasoning_levels: []
               })
           ]},
          {:codex_missing_supported_reasoning_levels, "codex",
           [
             sh:
               codex_sh.(%{
                 slug: "gpt-missing-supported-reasoning-levels",
                 display_name: "Missing Supported Reasoning Levels"
               })
           ]},
          {:codex_null_supported_reasoning_levels, "codex",
           [
             sh:
               codex_sh.(%{
                 slug: "gpt-null-supported-reasoning-levels",
                 display_name: "Null Supported Reasoning Levels",
                 supported_reasoning_levels: nil
               })
           ]}
        ] do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          catalog = start_catalog(ctx, Keyword.put(overrides, :name, unique_name(label)))

          await(fn ->
            match?({[_ | _], :fresh}, ModelCatalog.get(@host, harness, catalog))
          end)

          {entries, :fresh} = ModelCatalog.get(@host, harness, catalog)
          expected_family = if harness == "claude", do: "claude-valid", else: "gpt-valid"
          assert Enum.map(entries, & &1.family) == [expected_family]
        end)

      assert log =~ "Skipping malformed #{String.capitalize(harness)}"
      assert log =~ "entry-index=2" or log =~ "claude-" or log =~ "gpt-"
    end
  end

  test "routing serves populated stale inventories and refuses unavailable ones", ctx do
    clock =
      start_supervised!(%{id: unique_name(:clock), start: {Agent, :start_link, [fn -> 0 end]}})

    failures =
      start_supervised!(%{
        id: unique_name(:failures),
        start: {Agent, :start_link, [fn -> false end]}
      })

    fetch = fn path, headers ->
      if Agent.get(failures, & &1),
        do: {:error, :fetch_failed},
        else: ctx.claude_fetch.(path, headers)
    end

    catalog =
      start_catalog(ctx,
        ttl_ms: 10,
        now: fn -> Agent.get(clock, & &1) end,
        claude_fetch: fetch
      )

    await_fresh(catalog, "claude")

    opus_high = Model.new("claude-opus-5", effort: "high")

    assert {:ok, %{harness: "claude", health: :fresh}} =
             ModelCatalog.route(@host, "claude", opus_high, catalog)

    assert {:error, %Unroutable{cause: :family_absent, health: [{"claude", :fresh}]}} =
             ModelCatalog.route(@host, "claude", Model.new("absent"), catalog)

    Agent.update(clock, fn _ -> 11 end)
    Agent.update(failures, fn _ -> true end)

    await(fn -> ModelCatalog.get(@host, "claude", catalog) |> elem(1) == :stale end)

    assert {:ok, %{harness: "claude", health: :stale}} =
             ModelCatalog.route(@host, "claude", opus_high, catalog)

    assert {:error,
            %Unroutable{
              cause: :family_absent,
              health: [{"claude", :stale}],
              offered: offered
            }} = ModelCatalog.route(@host, "claude", Model.new("absent"), catalog)

    assert Enum.any?(offered, &match?(%{entry: %{family: "claude-opus-5"}}, &1))

    missing = unique_name(:missing_catalog)

    start_supervised!(
      {ModelCatalog,
       name: missing,
       base_dir: Path.join(ctx.base_dir, "missing"),
       db: ctx.db,
       sh: ctx.codex_sh,
       credential_status: fn _provider -> :onboarded end}
    )

    await(fn ->
      match?(
        {:error,
         %Unroutable{
           cause: :no_catalog,
           health: [{"claude", {:unavailable, :subscription_catalog_unavailable}}]
         }},
        ModelCatalog.route(@host, "claude", Model.new("anything"), missing)
      )
    end)
  end

  # The kind resolver falls back to `:subscription` when the lifecycle owner is
  # unreachable (`default_credential_kind/2`), and that fallback must never
  # become load-bearing: the GATE is `credential_status`, which refuses the same
  # condition one line earlier. This is the test that keeps the two apart — if
  # someone ever loosens the status default the way #21 did, this goes red rather
  # than a catalog quietly deriving against a guessed kind.
  test "an unreachable lifecycle owner is refused by the gate, not routed by the kind fallback",
       ctx do
    gated = unique_name(:gated_catalog)

    start_supervised!(
      {ModelCatalog,
       name: gated,
       base_dir: ctx.base_dir,
       db: ctx.db,
       sh: fn _command -> raise "no probe may run: the credential gate must refuse first" end,
       claude_fetch: fn _path, _headers ->
         raise "no probe may run: the credential gate must refuse first"
       end}
    )

    for harness <- ["claude", "codex"] do
      await(fn ->
        match?(
          {:error,
           %Unroutable{
             cause: :no_catalog,
             health: [
               {^harness, {:unavailable, {:needs_onboarding, :credential_server_unavailable}}}
             ]
           }},
          ModelCatalog.route(@host, harness, Model.new("anything"), gated)
        )
      end)
    end
  end

  test "a derivation that raises returns a typed redacted exception diagnostic", ctx do
    sentinel = "sk-fixture-SENTINEL-0123456789abcdef"
    catalog = unique_name(:raising_catalog)

    log =
      capture_log(fn ->
        start_catalog(ctx,
          name: catalog,
          credential_status: fn _provider -> :onboarded end,
          credential_kind: fn _provider -> raise ArgumentError, "kind failed near #{sentinel}" end
        )

        classification = {:exception, ArgumentError, "kind failed near [REDACTED:token]"}

        await(fn ->
          case ModelCatalog.get(@host, "claude", catalog) do
            {[], {:unavailable, reason}} -> ErrorDiagnostic.classified(reason) == classification
            _ -> false
          end
        end)

        assert {[], {:unavailable, reason}} = ModelCatalog.get(@host, "claude", catalog)
        assert ErrorDiagnostic.classified(reason) == classification

        assert %{
                 "kind" => "exception",
                 "operation" => "derive_catalog",
                 "phase" => "catalog_derivation",
                 "origin" => "model_catalog",
                 "host" => @host,
                 "harness" => "claude",
                 "exception" => %{
                   "type" => "ArgumentError",
                   "message" => "kind failed near [REDACTED:token]",
                   "stacktrace" => [_ | _]
                 }
               } = ErrorDiagnostic.of(reason)

        refute inspect(ErrorDiagnostic.of(reason)) =~ sentinel
      end)

    assert log =~ "model catalog derivation raised"
    assert log =~ "derive_catalog"
    assert log =~ "ArgumentError"
    assert log =~ "stacktrace"
    refute log =~ sentinel
  end

  test "a caught derivation failure returns its typed redacted reason", ctx do
    sentinel = "sk-fixture-SENTINEL-0123456789abcdef"
    catalog = unique_name(:throwing_catalog)

    log =
      capture_log(fn ->
        start_catalog(ctx,
          name: catalog,
          credential_status: fn _provider -> :onboarded end,
          credential_kind: fn _provider -> throw("kind failed near #{sentinel}") end
        )

        classification = {:throw, "kind failed near [REDACTED:token]"}

        await(fn ->
          case ModelCatalog.get(@host, "claude", catalog) do
            {[], {:unavailable, reason}} -> ErrorDiagnostic.classified(reason) == classification
            _ -> false
          end
        end)

        assert {[], {:unavailable, reason}} = ModelCatalog.get(@host, "claude", catalog)
        assert ErrorDiagnostic.classified(reason) == classification

        assert %{
                 "kind" => "throw",
                 "operation" => "derive_catalog",
                 "phase" => "catalog_derivation",
                 "origin" => "model_catalog",
                 "host" => @host,
                 "harness" => "claude",
                 "reason" => "kind failed near [REDACTED:token]",
                 "stacktrace" => [_ | _]
               } = ErrorDiagnostic.of(reason)

        refute inspect(ErrorDiagnostic.of(reason)) =~ sentinel
      end)

    assert log =~ "model catalog derivation caught"
    assert log =~ "derive_catalog"
    assert log =~ "stacktrace"
    refute log =~ sentinel
  end

  test "an unreadable credential store is the catalog health and warning reason", ctx do
    reason =
      {:credential_store_unreadable,
       %{path: Path.join(ctx.base_dir, "auth/claude"), found: :symlink, expected: :directory}}

    catalog = unique_name(:unreadable_store_catalog)

    log =
      capture_log(fn ->
        start_catalog(ctx,
          name: catalog,
          credential_status: fn _provider -> :onboarded end,
          credential_kind: fn _provider -> {:error, reason} end
        )

        for harness <- ["claude", "codex"] do
          expected = {[], {:unavailable, reason}}
          await(fn -> ModelCatalog.get(@host, harness, catalog) == expected end)
          assert ModelCatalog.get(@host, harness, catalog) == expected
        end
      end)

    assert log =~ "refresh degraded: #{inspect(reason)}"
  end

  test "an unconfigured optional catalog stays quiet while a configured failure still warns",
       ctx do
    missing = {:needs_onboarding, :missing}
    quiet_catalog = unique_name(:optional_harness_missing)
    {:ok, credential_checks} = Agent.start_link(fn -> 0 end)
    {:ok, clock} = Agent.start_link(fn -> 0 end)

    quiet_log =
      capture_log(fn ->
        start_catalog(ctx,
          name: quiet_catalog,
          now: fn -> Agent.get(clock, & &1) end,
          credential_status: fn
            provider, _host when provider in [:opencode_go, :local_openai] ->
              Agent.update(credential_checks, &(&1 + 1))
              missing

            _provider, _host ->
              :onboarded
          end
        )

        expected = {[], {:unavailable, missing}}
        await(fn -> ModelCatalog.get(@host, "pi", quiet_catalog) == expected end)
        assert ModelCatalog.get(@host, "pi", quiet_catalog) == expected

        first_check_count = Agent.get(credential_checks, & &1)
        assert first_check_count >= 2
        Agent.update(clock, fn _ -> :timer.seconds(60) end)
        assert ModelCatalog.get(@host, "pi", quiet_catalog) == expected

        await(fn -> Agent.get(credential_checks, & &1) >= first_check_count + 2 end)

        await(fn ->
          state = :sys.get_state(quiet_catalog)
          cache = state.entries[{@host, "pi"}]
          not cache.refreshing and state.background == nil and :queue.is_empty(state.pending)
        end)
      end)

    refute quiet_log =~ "model catalog pi on #{@host} refresh degraded"

    failure_catalog = unique_name(:configured_harness_failure)

    failure_log =
      capture_log(fn ->
        start_catalog(ctx,
          name: failure_catalog,
          credential_status: fn
            provider when provider in [:opencode_go, :local_openai] -> missing
            _provider -> :onboarded
          end,
          claude_fetch: fn _path, _headers -> {:error, :network_down} end
        )

        await(fn ->
          ModelCatalog.get(@host, "claude", failure_catalog) ==
            {[], {:unavailable, :network_down}}
        end)
      end)

    assert failure_log =~
             "model catalog claude on #{@host} refresh degraded: :network_down"
  end

  test "failed fetch, malformed JSON, and a refused grant degrade without crashing readers",
       ctx do
    for {label, opts, harness, reason} <- [
          {:failed, [claude_fetch: fn _, _ -> {:error, :network_down} end], "claude",
           :network_down},
          {:malformed, [claude_fetch: fn _, _ -> {:ok, "{"} end], "claude",
           {:malformed_json, {:unexpected_end, 1}}},
          # The vendor's own sentence, verbatim — this is the 401 body the live
          # endpoint returns for a grant that needs signing in again.
          {:refused_grant,
           [
             sh: fn _command ->
               catalog_reply(~s({"detail":"Could not parse your authentication token."}), 401)
             end
           ], "codex",
           {:http_status, 401, ~s({"detail":"Could not parse your authentication token."})}}
        ] do
      name = unique_name(label)
      catalog = start_catalog(ctx, Keyword.put(opts, :name, name))

      if label == :refused_grant do
        await(fn ->
          match?(
            {[], {:unavailable, {:terminal_credential_failure, _incident_id}}},
            ModelCatalog.get(@host, harness, catalog)
          )
        end)

        assert %{id: incident_id} =
                 Tightbeam.TerminalCredentialFailure.get_open(ctx.db, @host, harness)

        assert ModelCatalog.get(@host, harness, catalog) ==
                 {[], {:unavailable, {:terminal_credential_failure, incident_id}}}
      else
        await(fn -> ModelCatalog.get(@host, harness, catalog) == {[], {:unavailable, reason}} end)
      end

      assert {:error, %Unroutable{cause: :no_catalog}} =
               ModelCatalog.route(@host, harness, Model.new("absent"), catalog)
    end

    Archetypes.load!(ctx.base_dir)
    # org_options is the globals-facing form: it reads the default-named DB.
    start_supervised!({Tightbeam.DB, path: ":memory:", name: Tightbeam.DB}, id: :global_db)
    :ok = Placement.ensure_schema(Tightbeam.DB)
    assert is_map(Gateway.org_options())
  end

  # Issue #9: Claude Code rotates `.credentials.json` inside the harness home
  # (write-temp-then-rename), which severs the symlink to the store copy. The
  # store copy freezes on the pre-rotation token and the provider revokes it,
  # so every refresh 401s "revoked" against a token that is fine everywhere
  # else. The store credential here is deliberately stale/wrong; the home
  # copy under `homes/<host>/claude` is the rotated one the vendor actually
  # wrote, and only it authenticates -- proving the recovered catalog came
  # from a real harvest-and-retry, not a lucky second read of the same file.
  test "the current home API key avoids a stale legacy credential without harvest or retry",
       ctx do
    stale_store = "sk-ant-api03-STALE"
    File.mkdir_p!(Path.join([ctx.base_dir, "auth", "claude"]))
    File.write!(Path.join([ctx.base_dir, "auth", "claude", ".credentials.json"]), stale_store)

    rotated_home = "sk-ant-api03-ROTATED"
    home = Path.join([ctx.base_dir, "homes", @host, "claude"])
    File.mkdir_p!(home)
    File.write!(Path.join(home, ".credentials.json"), rotated_home)

    claude_json = fixture_body("claude_models.jsonc")

    claude_fetch = fn
      "/v1/models?limit=100", headers ->
        if List.keyfind(headers, ~c"x-api-key", 0) == {~c"x-api-key", ~c"sk-ant-api03-ROTATED"} do
          {:ok, claude_json}
        else
          {:error,
           {:http_status, 401,
            ~s({"type":"error","error":{"type":"authentication_error","message":"API key is invalid."}})}}
        end

      "/v1/models/claude-haiku-4-5-20251001", _headers ->
        ctx.claude_fetch.("/v1/models/claude-haiku-4-5-20251001", [])
    end

    log =
      capture_log(fn ->
        catalog =
          start_catalog(ctx, claude_fetch: claude_fetch, credential_kind: fn _ -> :api_key end)

        await_fresh(catalog, "claude")

        assert {[_ | _], :fresh} = ModelCatalog.get(@host, "claude", catalog)
      end)

    refute log =~ "revoked"

    assert File.read!(Path.join([ctx.base_dir, "auth", "claude", ".credentials.json"])) ==
             stale_store

    assert File.read!(Path.join(home, ".credentials.json")) == rotated_home
  end

  test "a subscription 401 opens one durable incident and suppresses later catalog starts", ctx do
    stale_store = ~s({"claudeAiOauth":{"accessToken":"fixture-token-STALE"}})
    File.mkdir_p!(Path.join([ctx.base_dir, "auth", "claude"]))
    File.write!(Path.join([ctx.base_dir, "auth", "claude", ".credentials.json"]), stale_store)

    home = Path.join([ctx.base_dir, "homes", @host, "claude"])
    File.mkdir_p!(home)

    File.write!(
      Path.join(home, ".credentials.json"),
      ~s({"claudeAiOauth":{"accessToken":"fixture-token-ROTATED"}})
    )

    revoked =
      ~s({"type":"error","error":{"type":"authentication_error","message":"OAuth access token has been revoked."}})

    fetches = :counters.new(1, [])

    claude_fetch = fn "/v1/models?limit=100", _headers ->
      :counters.add(fetches, 1, 1)

      case :counters.get(fetches, 1) do
        1 -> {:error, {:http_status, 401, revoked}}
        count -> flunk("catalog fetched #{count} times")
      end
    end

    catalog = start_catalog(ctx, claude_fetch: claude_fetch)

    await(fn ->
      match?(
        {[], {:unavailable, {:terminal_credential_failure, _incident_id}}},
        ModelCatalog.get(@host, "claude", catalog)
      )
    end)

    assert :counters.get(fetches, 1) == 1

    assert %{id: incident_id} =
             Tightbeam.TerminalCredentialFailure.get_open(ctx.db, @host, "claude")

    assert {:error, %Unroutable{} = unroutable} =
             ModelCatalog.route(@host, "claude", Model.new("anything"), catalog)

    assert Unroutable.message(unroutable) =~ incident_id
    refute Unroutable.message(unroutable) =~ "revoked"

    later = start_catalog(ctx, name: unique_name(:later_probe), claude_fetch: claude_fetch)

    await(fn ->
      ModelCatalog.get(@host, "claude", later) ==
        {[], {:unavailable, {:terminal_credential_failure, incident_id}}}
    end)

    assert :counters.get(fetches, 1) == 1

    assert File.read!(Path.join([ctx.base_dir, "auth", "claude", ".credentials.json"])) ==
             stale_store

    assert File.read!(Path.join(home, ".credentials.json")) =~ "fixture-token-ROTATED"
  end

  test "an api-key 401 is never treated as a rotation and never harvested", ctx do
    store = Path.join([ctx.base_dir, "auth", "claude", ".credentials.json"])
    File.mkdir_p!(Path.dirname(store))
    File.write!(store, "sk-ant-api03-STALE")

    home = Path.join([ctx.base_dir, "homes", @host, "claude"])
    File.mkdir_p!(home)
    File.write!(Path.join(home, ".credentials.json"), "sk-ant-api03-ROTATED")

    claude_fetch = fn "/v1/models?limit=100", _headers ->
      {:error, {:http_status, 401, ~s({"detail":"API key is invalid."})}}
    end

    catalog =
      start_catalog(ctx,
        claude_fetch: claude_fetch,
        credential_kind: fn _provider -> :api_key end
      )

    await(fn ->
      match?(
        {[], {:unavailable, {:terminal_credential_failure, _incident_id}}},
        ModelCatalog.get(@host, "claude", catalog)
      )
    end)

    assert File.read!(store) == "sk-ant-api03-STALE"
    assert Tightbeam.TerminalCredentialFailure.open?(ctx.db, @host, "claude")
  end

  test "a remote Claude subscription leaves its login and legacy store untouched", ctx do
    remote_base = Path.join(ctx.base_dir, "remote-root")
    store = Path.join([remote_base, "auth", "claude", ".credentials.json"])
    File.mkdir_p!(Path.dirname(store))
    stale_store = ~s({"claudeAiOauth":{"accessToken":"fixture-token-STALE"}})
    File.write!(store, stale_store)

    home = Path.join([remote_base, "homes", "sat", "claude"])
    File.mkdir_p!(home)
    credential_path = Path.join(home, ".credentials.json")
    credential = ~s({"claudeAiOauth":{"accessToken":"fixture-token-ROTATED"}})
    File.write!(credential_path, credential)

    {:ok, _entry} =
      Placement.register_host(ctx.db, "sat", %{
        ssh: "sat.example",
        base_dir: remote_base,
        cli_bin: nil
      })

    owner = self()

    sh = fn command ->
      if claude_probe?(command), do: send(owner, :unexpected_subscription_probe)
      catalog_reply(JSON.encode!(%{models: []}))
    end

    catalog = start_catalog(ctx, sh: sh, claude_fetch: nil)
    expected = {[], {:unavailable, :subscription_catalog_unavailable}}
    await(fn -> ModelCatalog.get("sat", "claude", catalog) == expected end)

    refute_received :unexpected_subscription_probe
    assert File.read!(store) == stale_store
    assert File.read!(credential_path) == credential
    refute Tightbeam.TerminalCredentialFailure.open?(ctx.db, "sat", "claude")
  end

  test "missing Credentials server fails catalog refresh closed", ctx do
    parent = self()
    name = unique_name(:missing_credentials)

    refute Process.whereis(Tightbeam.Credentials)

    start_supervised!(
      {ModelCatalog,
       name: name,
       base_dir: ctx.base_dir,
       db: ctx.db,
       claude_fetch: fn path, headers ->
         send(parent, :provider_io)
         ctx.claude_fetch.(path, headers)
       end,
       sh: fn command ->
         send(parent, :provider_io)
         ctx.codex_sh.(command)
       end}
    )

    unavailable = {:unavailable, {:needs_onboarding, :credential_server_unavailable}}

    # Every REGISTERED harness, not just the two with a stub: a refresh Task is the
    # only thing that could do provider IO, and the refute below means nothing
    # while one is still in flight. Waiting for all of them to report closes that
    # set — and it stays closed because `@default_ttl_ms` is 15 minutes, so the
    # polling `get` calls here cannot dispatch a second round. That TTL is
    # load-bearing for the refute: hand this test a short `ttl_ms:`, or a second
    # host, and it goes back to racing a live Task with nothing going red.
    await(fn ->
      Enum.all?(Tightbeam.Harness.all(), fn harness ->
        ModelCatalog.get(@host, harness.wire_name(), name) == {[], unavailable}
      end)
    end)

    refute_receive :provider_io
  end

  test "a hung refresh never blocks a reader or concurrent org-options list", ctx do
    parent = self()

    hung_fetch = fn _path, _headers ->
      send(parent, {:fetch_started, self()})

      receive do
        :release -> {:error, :released}
      end
    end

    catalog = start_catalog(ctx, name: ModelCatalog, claude_fetch: hung_fetch)
    assert_receive {:fetch_started, fetch_pid}
    Archetypes.load!(ctx.base_dir)
    # org_options is the globals-facing form: it reads the default-named DB.
    start_supervised!({Tightbeam.DB, path: ":memory:", name: Tightbeam.DB}, id: :global_db)
    :ok = Placement.ensure_schema(Tightbeam.DB)

    {reader_us, {[], {:unavailable, :not_derived}}} =
      :timer.tc(fn -> ModelCatalog.get(@host, "claude", catalog) end)

    {list_us, options} = :timer.tc(&Gateway.org_options/0)

    # The defect is a reader QUEUED BEHIND the hung refresh, and that has a floor,
    # not a slope: it waits out `GenServer.call`'s 5s and then comes back in the
    # shape the match above already refuses. So the number only has to separate
    # "served while the fetch hangs" from that floor. Three ordered quantities,
    # measured on a 4-core linux box 2026-07-29: served costs 44-122us idle and
    # 12ms (read) / 74ms (list) with the four cores 3x oversubscribed; the bound
    # below is 1s; the blocked floor is 5s. The old 100_000 sat inside the loaded
    # range, so a busy runner failed it with nothing wrong — and a wall-clock
    # budget that a healthy machine can miss reports load as a defect.
    assert reader_us < 1_000_000
    assert list_us < 1_000_000
    # No catalog has been derived yet, so the list offers the known models.
    known_ids =
      Enum.map(Tightbeam.KnownModels.Lookup.entries("claude"), fn {id, _row} -> id end)

    assert known_ids != []
    assert Enum.map(options.models[@host]["claude"], & &1.id) == known_ids
    send(fetch_pid, :release)
  end

  # THE ONE OWNER of "can this be routed, and if not why". Every cause gets a
  # POSITIVE assertion: a distinction over five cases that only refutes four of
  # them cannot catch the fifth clause going wrong, and the defect this replaced
  # was exactly a clause naming the wrong cause while every refute stayed green.
  describe "route" do
    test "routes a complete selection, and carries the provider and the entry", ctx do
      catalog = start_catalog(ctx)
      await_fresh(catalog, "codex")

      assert {:ok, routed} =
               ModelCatalog.route(
                 @host,
                 "codex",
                 Model.new("gpt-5.6-sol", effort: "medium"),
                 catalog
               )

      # The routed answer carries what its callers used to look up a SECOND time
      # after validation — the lookup that could not represent a miss and raised.
      assert routed.harness == "codex"
      assert routed.provider == "openai"
      assert routed.entry.family == "gpt-5.6-sol"
    end

    test "a tiered model named with NO tier needs an effort, and says which", ctx do
      catalog = start_catalog(ctx)
      await_fresh(catalog, "codex")

      assert {:error, %Unroutable{cause: :needs_effort} = unroutable} =
               ModelCatalog.route(@host, "codex", Model.new("gpt-5.6-sol"), catalog)

      message = Unroutable.message(unroutable)
      assert message =~ "has effort tiers"
      assert message =~ "low|medium|high"
      assert Unroutable.code(unroutable) == "invalid"

      # THE LIE THIS EXISTS TO END: the model IS in the live catalog. A refusal
      # that says otherwise sends the reader hunting for a model already there.
      refute message =~ "is not offered by"
      refute message =~ "not in a fresh harness inventory"
    end

    test "a tier the model does not offer is refused as a TIER, not as a missing model", ctx do
      catalog = start_catalog(ctx)
      await_fresh(catalog, "codex")

      assert {:error, %Unroutable{cause: :effort_not_offered} = unroutable} =
               ModelCatalog.route(
                 @host,
                 "codex",
                 Model.new("gpt-5.6-sol", effort: "unobtainium"),
                 catalog
               )

      message = Unroutable.message(unroutable)
      assert message =~ ~s(does not offer effort "unobtainium")
      assert message =~ "offered: low|medium|high"
      refute message =~ "is not offered by"
    end

    test "an effort named for an UNTIERED model says the model has no tiers", ctx do
      catalog = start_catalog(ctx)
      await_fresh(catalog, "fixture")

      assert {:error, %Unroutable{cause: :effort_not_offered} = unroutable} =
               ModelCatalog.route(
                 @host,
                 "fixture",
                 Model.new("fixture-model", effort: "medium"),
                 catalog
               )

      message = Unroutable.message(unroutable)
      assert message =~ "has no effort tiers"
      assert message =~ ~s(it names "medium")
    end

    test "a model no fresh inventory names is absent, and the refusal says what IS offered",
         ctx do
      catalog = start_catalog(ctx)
      await_fresh(catalog, "codex")

      assert {:error, %Unroutable{cause: :family_absent} = unroutable} =
               ModelCatalog.route(@host, "codex", Model.new("no-such-model"), catalog)

      message = Unroutable.message(unroutable)
      assert message =~ ~s("no-such-model" is not offered by codex on host testhost)
      assert message =~ "offered: gpt-5.6-sol"
      assert Unroutable.code(unroutable) == "model_unavailable"
      refute message =~ "effort tiers"
    end

    test "a catalog that could not be derived blames the CATALOG and names the repair", ctx do
      catalog =
        start_catalog(ctx,
          claude_fetch: fn _path, _headers -> {:error, :network_down} end,
          credential_status: fn _provider -> {:needs_onboarding, :no_credential} end
        )

      await(fn ->
        match?(
          {[], {:unavailable, {:needs_onboarding, :no_credential}}},
          ModelCatalog.get(@host, "claude", catalog)
        )
      end)

      assert {:error, %Unroutable{cause: :no_catalog} = unroutable} =
               ModelCatalog.route(@host, "claude", Model.new("claude-opus-5"), catalog)

      message = Unroutable.message(unroutable)
      assert message =~ "anthropic has no usable credential on testhost"
      assert message =~ "run tightbeam onboard anthropic on testhost"
      assert Unroutable.code(unroutable) == "catalog_unavailable"

      # It is not a verdict on the model: nothing here can see whether the host
      # offers it.
      refute message =~ "is not offered by"
    end

    # The codex models endpoint drops every model for a too-old client_version
    # and returns 200. This lesson lived in ONE of the four mechanisms; it is
    # asserted here because it now reaches all of them through one sentence.
    test "route/2 folds over the fleet and names the one harness that can take it", ctx do
      catalog = start_catalog(ctx)
      await_fresh(catalog, "claude")
      await_fresh(catalog, "codex")

      assert {:ok, %{harness: "codex"}} =
               ModelCatalog.route(@host, Model.new("gpt-5.6-sol", effort: "medium"), catalog)

      assert {:ok, %{harness: "claude"}} =
               ModelCatalog.route(@host, Model.new("claude-opus-5", effort: "high"), catalog)
    end

    test "a selection two harnesses could each take is ambiguous, and names them", ctx do
      catalog =
        start_catalog(ctx,
          claude_fetch: fn "/v1/models?limit=100", _headers ->
            {:ok, JSON.encode!(%{"data" => [context_variant_model("shared-model")]})}
          end,
          sh: fn _command ->
            catalog_reply(
              JSON.encode!(%{
                models: [
                  %{
                    "slug" => "shared-model",
                    "display_name" => "Shared",
                    "supported_reasoning_levels" => [
                      %{"effort" => "low"},
                      %{"effort" => "high"}
                    ],
                    "context_window" => 200_000
                  }
                ]
              })
            )
          end
        )

      await_fresh(catalog, "claude")
      await_fresh(catalog, "codex")

      assert {:error, %Unroutable{cause: :ambiguous} = unroutable} =
               ModelCatalog.route(@host, Model.new("shared-model", effort: "high"), catalog)

      message = Unroutable.message(unroutable)
      assert message =~ "claude"
      assert message =~ "codex"
      assert Unroutable.code(unroutable) == "ambiguous_ref"

      # A remedy the API cannot express is the same failure as the wrong cause: a
      # selection is a MODEL, with no harness field, and every caller of the
      # fleet answer hands one straight in.
      refute message =~ "name the harness"
      assert message =~ "name a model only one of them offers"
    end

    # ROUTABILITY IS A QUESTION ABOUT THE WHOLE FLEET. One harness tiering a
    # model says nothing while another offers it untiered, where a tierless
    # selection is COMPLETE and uniquely routable. Refusing on the first tiered
    # entry found is the narrower question that blocked a valid ruling.
    test "a tierless selection routes to the harness that offers the model untiered", ctx do
      catalog =
        start_catalog(ctx,
          claude_fetch: fn "/v1/models?limit=100", _headers ->
            {:ok, JSON.encode!(%{"data" => [context_variant_model("shared-model")]})}
          end,
          sh: fn _command ->
            catalog_reply(
              JSON.encode!(%{
                models: [
                  %{
                    "slug" => "shared-model",
                    "display_name" => "Shared",
                    "supported_reasoning_levels" => [],
                    "context_window" => 200_000
                  }
                ]
              })
            )
          end
        )

      await_fresh(catalog, "claude")
      await_fresh(catalog, "codex")

      assert {:ok, %{harness: "codex"}} =
               ModelCatalog.route(@host, Model.new("shared-model"), catalog)

      # …and the same fleet refuses the tierless selection's opposite by name:
      # claude has it tiered, codex untiered, so an effort claude does not offer
      # is a TIER refusal, not an absent model.
      assert {:error, %Unroutable{cause: :effort_not_offered} = unroutable} =
               ModelCatalog.route(@host, Model.new("shared-model", effort: "medium"), catalog)

      assert Unroutable.message(unroutable) =~ "claude (high|low)"
    end

    test "a fleet with no fresh catalog at all blames the catalogs, not the model", ctx do
      catalog =
        start_catalog(ctx, credential_status: fn _provider -> {:needs_onboarding, :missing} end)

      await(fn ->
        match?(
          {:error, %Unroutable{cause: :no_catalog}},
          ModelCatalog.route(@host, Model.new("claude-opus-5", effort: "high"), catalog)
        )
      end)

      assert {:error, %Unroutable{cause: :no_catalog, harness: nil} = unroutable} =
               ModelCatalog.route(@host, Model.new("claude-opus-5", effort: "high"), catalog)

      # One story per harness consulted, so nothing is hidden behind a summary.
      assert length(unroutable.health) == length(Tightbeam.Harness.all())
      assert Unroutable.message(unroutable) =~ "claude"
      assert Unroutable.message(unroutable) =~ "codex"
    end
  end

  test "every derived ref validates and absent refs do not", ctx do
    catalog = start_catalog(ctx)
    await_fresh(catalog, "claude")
    await_fresh(catalog, "codex")

    # Every entry contributes at least one selection: each tier for a model with
    # tiers, and the nil-effort selection for one without. Iterating
    # `entry.efforts` alone SKIPPED every untiered entry silently, and a catalog
    # of nothing but untiered models would have asserted nothing at all — so the
    # count is asserted too, and it is derived from the catalog, not a literal.
    selections =
      for harness <- ["claude", "codex"],
          entry <- ModelCatalog.get(catalog)[{@host, harness}],
          effort <- if(entry.efforts == [], do: [nil], else: entry.efforts) do
        {harness, Model.new(entry.family, context: entry.context, effort: effort)}
      end

    expected_count =
      for harness <- ["claude", "codex"],
          entry <- ModelCatalog.get(catalog)[{@host, harness}],
          reduce: 0 do
        total -> total + max(length(entry.efforts), 1)
      end

    assert length(selections) == expected_count
    assert expected_count > 0

    for {harness, selection} <- selections do
      assert {:ok, %{harness: ^harness}} = ModelCatalog.route(@host, harness, selection, catalog)
    end

    # An untiered entry REFUSES an effort, and a tiered one refuses its absence.
    # Both directions are the entry's call, and each is refused BY ITS OWN NAME:
    # neither is a missing model.
    for {harness, selection} <- selections do
      {entry, :fresh} = ModelCatalog.entry(@host, harness, selection, catalog)

      {flipped, expected} =
        if entry.efforts == [],
          do: {%{selection | effort: "medium"}, :effort_not_offered},
          else: {%{selection | effort: nil}, :needs_effort}

      assert {:error, %Unroutable{cause: ^expected}} =
               ModelCatalog.route(@host, harness, flipped, catalog)
    end

    assert {:error, %Unroutable{cause: :family_absent}} =
             ModelCatalog.route(
               @host,
               "claude",
               Model.new("opus", context: "1m", effort: "low"),
               catalog
             )

    source =
      [Path.expand("../lib", __DIR__), Path.expand("../config", __DIR__)]
      |> Enum.flat_map(&Path.wildcard(Path.join(&1, "**/*.{ex,exs}")))
      |> Enum.map(&File.read!/1)
      |> Enum.join("\n")

    refute source =~ "@" <> "model_catalog"
    refute source =~ "model_" <> "pins"
  end

  # per-host-catalogs-v1. Credentials are host-local, so entitlements are, so a
  # catalog is a fact about ONE host's account and is established on that host.
  # per-host-catalogs-v1. Credentials are host-local, so entitlements are, so a
  # catalog is a fact about ONE host's account and is established on that host.
  # Both harnesses now do the same thing: a script on the owning host reads a
  # local credential, makes one HTTPS call, and returns JSON.
  describe "per-host catalogs" do
    setup ctx do
      # The satellite's base_dir is a REAL directory holding REAL grants, so the
      # no-token-bytes assertions have something to catch. If either probe ever
      # read these files locally and interpolated them, the secret would appear
      # in the command line the test captures.
      satellite_base = Path.join(ctx.base_dir, "satellite-root")
      File.mkdir_p!(Path.join([satellite_base, "homes", "satellite", "claude"]))
      File.mkdir_p!(Path.join([satellite_base, "homes", "satellite", "codex"]))

      File.write!(
        Path.join([satellite_base, "homes", "satellite", "claude", ".credentials.json"]),
        @claude_secret
      )

      File.write!(
        Path.join([satellite_base, "homes", "satellite", "codex", "auth.json"]),
        JSON.encode!(%{tokens: %{access_token: @codex_secret}})
      )

      {:ok, _entry} =
        Placement.register_host(ctx.db, "satellite", %{
          ssh: "sat.example",
          base_dir: satellite_base,
          cli_bin: nil
        })

      %{satellite_base: satellite_base}
    end

    test "each host's catalog is its own, and neither token reaches a command line", ctx do
      parent = self()

      satellite_claude =
        JSON.encode!(%{
          data: [
            %{
              id: "satellite-only",
              display_name: "Satellite Only",
              max_input_tokens: 1_000,
              capabilities: %{effort: %{}}
            }
          ]
        })

      sh = fn command ->
        send(parent, {:probe, command})

        case claude_probe?(command) do
          true -> catalog_reply(satellite_claude)
          false -> catalog_reply(ctx.codex_json)
        end
      end

      catalog =
        start_catalog(ctx,
          sh: sh,
          credential_kind: fn
            :anthropic, "satellite" -> :api_key
            _provider, _host -> :subscription
          end
        )

      await_fresh(catalog, "claude", "satellite")
      await_fresh(catalog, "claude")

      # The satellite's account, not the gateway's — and the gateway's entry is
      # untouched by the satellite's answer.
      assert {[%{family: "satellite-only"}], :fresh} =
               ModelCatalog.get("satellite", "claude", catalog)

      {local, :fresh} = ModelCatalog.get(@host, "claude", catalog)
      refute Enum.any?(local, &(&1.family == "satellite-only"))

      claude = probe_command!(:claude)
      claude_line = Enum.join(claude, " ")
      refute claude_line =~ @claude_secret

      # Only the API-key file path crosses SSH. The satellite constructs the header.
      credential_file =
        Path.join([ctx.satellite_base, "homes", "satellite", "claude", ".credentials.json"])

      assert claude_line =~ "catalog-probe anthropic api_key"
      assert claude_line =~ credential_file
      refute claude_line =~ "python3"
      refute claude_line =~ "credential=$("

      # No authorization header on the command line at all: the binary builds it from the
      # file it just read. The old form referenced a shell variable, which was safe; this
      # form has nothing to reference.
      refute claude_line =~ "authorization:"
      refute claude_line =~ "Bearer"
      assert ["ssh" | claude_rest] = claude
      assert "sat.example" in claude_rest

      codex = probe_command!(:codex, "sat.example")
      codex_line = Enum.join(codex, " ")
      refute codex_line =~ @codex_secret
      assert codex_line =~ "token=$(node -e "

      assert codex_line =~
               Path.join([ctx.satellite_base, "homes", "satellite", "codex", "auth.json"])

      assert codex_line =~ ~s(-H "authorization: Bearer $token")

      # The gateway's own codex probe is the same script without the ssh: one
      # shape for both localities, each reading its own host's grant.
      local_codex = probe_command!(:codex, :local)
      assert ["sh", "-c", script] = local_codex
      assert script =~ Path.join([ctx.base_dir, "homes", @host, "codex", "auth.json"])
      refute script =~ ctx.satellite_base
    end

    test "a satellite catalog-probe mismatch names the registered host", ctx do
      sh = fn command ->
        if Enum.member?(command, "sat.example") and claude_probe?(command) do
          {"unknown command: catalog-probe\n", 2}
        else
          catalog_reply(ctx.codex_json)
        end
      end

      catalog =
        start_catalog(ctx,
          sh: sh,
          credential_kind: fn
            :anthropic, "satellite" -> :api_key
            _provider, _host -> :subscription
          end
        )

      expected =
        {[], {:unavailable, {:satellite_command_version_mismatch, "satellite", "catalog-probe"}}}

      await(fn -> ModelCatalog.get("satellite", "claude", catalog) == expected end)

      assert ModelCatalog.get("satellite", "claude", catalog) == expected
    end

    test "without CODEX_PATH the codex client_version comes from the owning host's adapter engine",
         ctx do
      parent = self()

      sh = fn command ->
        send(parent, {:probe, command})
        catalog_reply(ctx.codex_json)
      end

      catalog = start_catalog(ctx, sh: sh)
      await_fresh(catalog, "codex", "satellite")

      command = probe_command!(:codex, "sat.example")
      line = Enum.join(command, " ")

      # `client_version` silently filters the catalog, so it must be the version
      # the engine ON THAT HOST reports, and the engine is the one bundled with
      # that host's adapter. A constant in our source would return 200 with an
      # empty list and blame the account.
      assert line =~ ~s|raw=$("$codex_engine" --version)|
      assert line =~ Path.join([ctx.satellite_base, "adapters/node_modules/.bin/codex-acp"])
      refute line =~ "raw=$(codex --version)"
      refute line =~ "codex_path="
      assert line =~ "client_version=${raw##* }"
      refute line =~ ~r/client_version=\d/

      # It is read from the host that runs the turn: the satellite's own auth.json.
      assert line =~ Path.join([ctx.satellite_base, "homes", "satellite", "codex", "auth.json"])
    end

    test "a subscription catalog executes the exact shell-safe CODEX_PATH binding", ctx do
      auth = Path.join([ctx.base_dir, "homes", @host, "codex", "auth.json"])
      File.mkdir_p!(Path.dirname(auth))
      File.write!(auth, JSON.encode!(%{tokens: %{access_token: "fixture-token"}}))

      codex_path = Path.join([ctx.base_dir, "Codex Builds", "O'Brien", "codex"])
      File.mkdir_p!(Path.dirname(codex_path))
      File.write!(codex_path, "#!/bin/sh\nprintf 'codex-cli 0.155.1\\n'\n")
      File.chmod!(codex_path, 0o755)

      fake_bin = Path.join(ctx.base_dir, "catalog-bin")
      body_path = Path.join(ctx.base_dir, "codex-catalog.json")
      curl_path = Path.join(fake_bin, "curl")
      File.mkdir_p!(fake_bin)
      File.write!(body_path, ctx.codex_json)
      File.write!(curl_path, "#!/bin/sh\ncat \"$CATALOG_BODY\"\nprintf '\\n200 0.155.1\\n'\n")
      File.chmod!(curl_path, 0o755)

      assert {:ok, _row} =
               Placement.set_env_overlay(
                 ctx.db,
                 @host,
                 "codex",
                 "CODEX_PATH",
                 codex_path,
                 "agent:test"
               )

      parent = self()

      sh = fn [command | args] = argv ->
        send(parent, {:probe, argv})

        if command == "sh" and codex_probe?(argv) do
          System.cmd(command, args,
            env: [
              {"PATH", fake_bin <> ":" <> (System.get_env("PATH") || "")},
              {"CATALOG_BODY", body_path}
            ]
          )
        else
          {"", 1}
        end
      end

      catalog = start_catalog(ctx, sh: sh)
      await_fresh(catalog, "codex")

      assert {[%{family: "gpt-5.6-sol"}], :fresh} = ModelCatalog.get(@host, "codex", catalog)
      assert ["sh", "-c", script] = probe_command!(:codex, :local)
      assert script =~ "codex_path=#{Support.shell_quote(codex_path)}"
      assert script =~ "raw=$(\"$codex_path\" --version)"
      refute script =~ "raw=$(codex --version)"
    end

    test "invalid or non-executable CODEX_PATH bindings fail closed without PATH fallback", ctx do
      auth = Path.join([ctx.base_dir, "homes", @host, "codex", "auth.json"])
      File.mkdir_p!(Path.dirname(auth))
      File.write!(auth, JSON.encode!(%{tokens: %{access_token: "fixture-token"}}))

      fake_bin = Path.join(ctx.base_dir, "fallback-bin")
      bare_marker = Path.join(ctx.base_dir, "bare-codex-ran")
      curl_marker = Path.join(ctx.base_dir, "curl-ran")
      File.mkdir_p!(fake_bin)

      File.write!(
        Path.join(fake_bin, "codex"),
        "#!/bin/sh\nprintf ran > #{Support.shell_quote(bare_marker)}\nprintf 'codex-cli 9.9.9\\n'\n"
      )

      File.write!(
        Path.join(fake_bin, "curl"),
        "#!/bin/sh\nprintf ran > #{Support.shell_quote(curl_marker)}\nprintf '{\"models\":[]}\\n200 9.9.9\\n'\n"
      )

      File.chmod!(Path.join(fake_bin, "codex"), 0o755)
      File.chmod!(Path.join(fake_bin, "curl"), 0o755)

      non_executable = Path.join(ctx.base_dir, "pinned-codex")
      File.write!(non_executable, "#!/bin/sh\nexit 0\n")
      File.chmod!(non_executable, 0o644)

      sh = fn [command | args] = argv ->
        if command == "sh" and codex_probe?(argv) do
          System.cmd(command, args,
            env: [{"PATH", fake_bin <> ":" <> (System.get_env("PATH") || "")}]
          )
        else
          {"", 1}
        end
      end

      for binding <- ["codex", non_executable] do
        assert {:ok, _row} =
                 Placement.set_env_overlay(
                   ctx.db,
                   @host,
                   "codex",
                   "CODEX_PATH",
                   binding,
                   "agent:test"
                 )

        catalog = start_catalog(ctx, sh: sh)

        # The class keeps the exit status that produced it.
        await(fn ->
          match?(
            {[],
             {:unavailable,
              {:diagnosed, {:codex_path_unusable, ^binding},
               %{"kind" => "probe_failed", "exitStatus" => 69}}}},
            ModelCatalog.get(@host, "codex", catalog)
          )
        end)
      end

      refute File.exists?(bare_marker)
      refute File.exists?(curl_marker)
    end

    test "an API-key catalog ignores CODEX_PATH and preserves the platform route", ctx do
      codex_path = "/opt/ignored subscription codex"

      assert {:ok, _row} =
               Placement.set_env_overlay(
                 ctx.db,
                 @host,
                 "codex",
                 "CODEX_PATH",
                 codex_path,
                 "agent:test"
               )

      parent = self()

      sh = fn command ->
        send(parent, {:probe, command})

        if String.contains?(Enum.join(command, " "), "model/list") do
          {~s({"models":[{"id":"gpt-5.6-sol","hidden":false,"supportedReasoningEfforts":[{"reasoningEffort":"medium"}]}],"engineVersion":"test"}),
           0}
        else
          catalog_reply(~s({"data":[{"id":"gpt-5.6-sol","object":"model"}]}))
        end
      end

      catalog =
        start_catalog(ctx,
          sh: sh,
          credential_kind: fn _provider -> :api_key end
        )

      await_fresh(catalog, "codex")
      assert ["sh", "-c", script] = probe_command!(:codex, :local)
      assert script =~ "api.openai.com/v1/models"
      refute script =~ codex_path
      refute script =~ "CODEX_PATH"
      refute script =~ "codex --version"
    end

    test "a 200 with an empty model list names the client_version that produced it", ctx do
      # The endpoint's silent filter: too old a client and every model is dropped,
      # with no error at all. The reason has to carry the version or the operator
      # is left blaming a perfectly good grant.
      sh = fn _command -> catalog_reply(JSON.encode!(%{models: []})) end
      catalog = start_catalog(ctx, sh: sh)

      await(fn ->
        ModelCatalog.get(@host, "codex", catalog) ==
          {[], {:unavailable, {:empty_catalog_for_client_version, "0.145.0"}}}
      end)
    end

    # Codex OWNS auth.json and rewrites it in place as it rotates; this probe is a
    # read-only second reader, so a read can land mid-rewrite. That is an accident
    # of timing, not a verdict on the grant — and reporting it as a bad credential
    # would send the operator to re-onboard a login that is working.
    #
    # Run against the GATEWAY's own host, because that is where the extraction
    # script actually executes here: on a satellite it runs inside the remote
    # shell, which a unit test has no business reaching. The script is the real
    # one; only the hosts we cannot run on are stubbed away.
    test "a torn read of auth.json is transient, and never a credential verdict", ctx do
      auth = Path.join([ctx.base_dir, "homes", @host, "codex", "auth.json"])
      File.mkdir_p!(Path.dirname(auth))

      whole =
        JSON.encode!(%{
          tokens: %{access_token: "tok", refresh_token: "r", account_id: "a"},
          auth_mode: "chatgpt"
        })

      # Local probes are ["sh", "-c", script] and run for real; anything bound for
      # another machine fails fast without touching the network.
      #
      # The real one is the ONLY external process the catalog suite spawns, and a
      # spawn on a shared runner has an unbounded tail, so the test says when it
      # returned instead of guessing how long it takes. Three ordered quantities,
      # measured 2026-07-29: the spawn itself is 24-38ms on the linux runner and
      # 128-168ms on the macOS one; the poll below then covers only the
      # Task -> GenServer hop that follows it (<1ms) inside its 100 x 5ms = 500ms
      # budget; the spawn gets the 10s bound of an external wait. Before this, the
      # 500ms poll covered the spawn as well — 13x the linux cost but only 3x the
      # macOS one — and one linux excursion past 500ms (run 30430140506) reported
      # it as "condition did not become true", the shape of a broken verdict
      # rather than of a slow runner.
      parent = self()

      sh = fn command ->
        if hd(command) == "sh" and codex_probe?(command) do
          result = Support.system_cmd_out(command)
          send(parent, {:probe_returned, elem(result, 1)})
          result
        else
          {"", 255}
        end
      end

      states = [
        # A genuine prefix of a genuine file — what a reader sees mid-rewrite.
        {:torn, binary_part(whole, 0, div(byte_size(whole), 2)),
         {:credential_read_torn, :retry_next_refresh}, 75},
        {:no_tokens_object, JSON.encode!(%{auth_mode: "chatgpt"}),
         {:credential_missing_access_token, auth}, 67},
        {:empty_token, JSON.encode!(%{tokens: %{access_token: ""}}),
         {:credential_missing_access_token, auth}, 67}
      ]

      # Each class carries the extraction exit status it was decided on, so a
      # misclassification can be checked against the code the probe returned.
      for {label, contents, expected, status} <- states do
        File.write!(auth, contents)
        catalog = start_catalog(ctx, name: unique_name(label), sh: sh)
        assert_receive {:probe_returned, _exit_status}, 10_000

        await(fn ->
          match?(
            {[],
             {:unavailable,
              {:diagnosed, ^expected, %{"kind" => "probe_failed", "exitStatus" => ^status}}}},
            ModelCatalog.get(@host, "codex", catalog)
          )
        end)
      end

      # ...and a file that simply is not there is a REAL "no grant on this host",
      # which must stay distinct from a torn read of one that is.
      File.rm!(auth)
      catalog = start_catalog(ctx, name: unique_name(:absent), sh: sh)
      assert_receive {:probe_returned, _exit_status}, 10_000

      await(fn ->
        match?(
          {[],
           {:unavailable,
            {:diagnosed, {:missing_credential, ^auth},
             %{"kind" => "probe_failed", "exitStatus" => 66}}}},
          ModelCatalog.get(@host, "codex", catalog)
        )
      end)

      {[], {:unavailable, reason}} = ModelCatalog.get(@host, "codex", catalog)
      assert ErrorDiagnostic.classified(reason) == {:missing_credential, auth}
    end

    test "an unreachable host degrades only its own entries", ctx do
      # 255 is ssh's own "could not connect".
      sh = fn command ->
        if Enum.member?(command, "sat.example"),
          do: {"", 255},
          else: catalog_reply(ctx.codex_json)
      end

      catalog =
        start_catalog(ctx,
          sh: sh,
          credential_kind: fn
            :anthropic, "satellite" -> :api_key
            _provider, _host -> :subscription
          end
        )

      unreachable = {[], {:unavailable, {:probe_failed, 255, ""}}}

      # Wait for the VERDICT, not for the shape of one. `:not_derived` is itself an
      # `{:unavailable, _}`, so the old wait was satisfied before the first probe
      # had run and waited for nothing at all — leaving the assertions below racing
      # the probe the wait was there to cover.
      await(fn -> ModelCatalog.get("satellite", "claude", catalog) == unreachable end)
      await(fn -> ModelCatalog.get("satellite", "codex", catalog) == unreachable end)

      assert ModelCatalog.get("satellite", "claude", catalog) == unreachable
      assert ModelCatalog.get("satellite", "codex", catalog) == unreachable

      # The gateway's own entries are established here and stay fresh.
      await_fresh(catalog, "claude")
      await_fresh(catalog, "codex")
    end

    test "a credential kind timeout keeps cached models and waits the credential retry interval",
         ctx do
      ttl_ms = :timer.minutes(15)
      retry_ms = :timer.seconds(60)
      key = {"satellite", "codex"}
      parent = self()
      {:ok, clock} = Agent.start_link(fn -> 0 end)
      {:ok, answering?} = Agent.start_link(fn -> true end)

      # Stands in for the satellite's credential server, which stops answering
      # while its host is unreachable.
      server =
        start_supervised!(
          {Task,
           fn ->
             :yes = :global.register_name({Tightbeam.Credentials, "satellite"}, self())
             send(parent, :credential_server_ready)
             serve_credential_kind(parent, answering?)
           end}
        )

      assert_receive :credential_server_ready, 2_000
      assert GenServer.whereis(Tightbeam.Credentials.server("satellite")) == server

      capture_log(fn ->
        # No `credential_kind` override: the real `Credentials.kind/2` call runs.
        catalog = unique_name(:kind_timeout_catalog)

        start_supervised!(
          {ModelCatalog,
           name: catalog,
           base_dir: ctx.base_dir,
           db: ctx.db,
           claude_fetch: ctx.claude_fetch,
           sh: ctx.codex_sh,
           ttl_ms: ttl_ms,
           now: fn -> Agent.get(clock, & &1) end,
           credential_status: fn
             :openai, "satellite" -> :onboarded
             _provider, _host -> {:needs_onboarding, :missing}
           end}
        )

        await_fresh(catalog, "codex", "satellite")
        assert_received :kind_requested
        {models, :fresh} = ModelCatalog.get("satellite", "codex", catalog)
        assert models != []

        settled = fn attempted_at ->
          await(fn ->
            state = :sys.get_state(catalog)
            cache = state.entries[key]

            not cache.refreshing and cache.attempted_at == attempted_at and
              state.background == nil and :queue.is_empty(state.pending)
          end)
        end

        settled.(0)
        # A harness that borrows this sign-in asked for its kind as well.
        flush(:kind_requested)

        # The catalog goes stale while the credential server is unresponsive.
        Agent.update(answering?, fn _ -> false end)
        Agent.update(clock, fn _ -> ttl_ms end)
        assert {^models, :stale} = ModelCatalog.get("satellite", "codex", catalog)
        assert_receive :kind_requested, 2_000
        settled.(ttl_ms)
        flush(:kind_requested)

        reason = :sys.get_state(catalog).entries[key].reason

        assert {:exit, {:timeout, {GenServer, :call, [_server, {:kind, :openai}, _timeout]}}} =
                 ErrorDiagnostic.classified(reason)

        assert %{"operation" => "derive_catalog", "host" => "satellite"} =
                 ErrorDiagnostic.of(reason)

        # Repeated reads inside the retry interval serve the cached models and
        # ask nothing.
        for elapsed <- [0, div(retry_ms, 2), retry_ms - 1] do
          Agent.update(clock, fn _ -> ttl_ms + elapsed end)
          assert {^models, :stale} = ModelCatalog.get("satellite", "codex", catalog)
          settled.(ttl_ms)
        end

        refute_received :kind_requested

        # The interval passes: one read, one retry.
        Agent.update(clock, fn _ -> ttl_ms + retry_ms end)
        assert {^models, :stale} = ModelCatalog.get("satellite", "codex", catalog)
        assert_receive :kind_requested, 2_000
        settled.(ttl_ms + retry_ms)
        flush(:kind_requested)
        assert {^models, :stale} = ModelCatalog.get("satellite", "codex", catalog)
        settled.(ttl_ms + retry_ms)
        refute_received :kind_requested

        # A sign-in change refreshes at once, with the clock still at the failure.
        Agent.update(answering?, fn _ -> true end)
        ModelCatalog.credential_present("satellite", :openai, catalog)
        assert_receive :kind_requested, 2_000
        await_fresh(catalog, "codex", "satellite")
        assert {^models, :fresh} = ModelCatalog.get("satellite", "codex", catalog)
      end)
    end
  end

  test "catalog retry classification matches connection failures and excludes sentinels", ctx do
    ttl_ms = :timer.minutes(15)
    retry_ms = :timer.seconds(60)
    key = {@host, "codex"}
    attempts = :counters.new(1, [])
    {:ok, clock} = Agent.start_link(fn -> 0 end)

    on_exit(fn ->
      if Process.alive?(clock), do: Agent.stop(clock)
    end)

    sh = fn command ->
      if codex_catalog_command?(command), do: :counters.add(attempts, 1, 1)
      ctx.codex_sh.(command)
    end

    catalog =
      start_catalog(ctx,
        sh: sh,
        ttl_ms: ttl_ms,
        now: fn -> Agent.get(clock, & &1) end
      )

    await_fresh(catalog, "codex")
    {models, :fresh} = ModelCatalog.get(@host, "codex", catalog)
    settled = fn ->
      await(fn ->
        state = :sys.get_state(catalog)
        cache = Map.fetch!(state.entries, key)

        not cache.refreshing and
          Enum.all?(Map.values(state.entries), &(not &1.refreshing)) and
          state.background == nil and :queue.is_empty(state.pending)
      end)
    end

    # A catalog entry can become fresh before its batched startup refresh drains.
    # Drain every harness refresh before counting synthetic failures.
    settled.()
    baseline_attempts = :counters.get(attempts, 1)

    Agent.update(clock, fn _ -> ttl_ms + retry_ms - 1 end)

    set_failure = fn reason ->
      :sys.replace_state(catalog, fn state ->
        cache = Map.fetch!(state.entries, key)

        stale = %{
          cache
          | derived_at: 0,
            attempted_at: ttl_ms,
            reason: reason,
            refreshing: false
        }

        versions = Map.update(state.versions, key, 1, &(&1 + 1))

        %{state | entries: Map.put(state.entries, key, stale), versions: versions}
      end)
    end

    connection_failures = [
      {:probe_failed, 7, "curl: (7) Failed to connect"},
      {:probe_failed, 7, "000"},
      {:probe_failed, 1, "catalog connection failed: connection refused"},
      {:network, {:failed_connect, [:econnrefused]}},
      {:unreachable, "ECONNREFUSED"},
      {:catalog_provider_failed, :local_openai,
       {:local_openai_catalog_failed, "named", {:unreachable, "ECONNRESET"}}},
      {:cursor_catalog_probe_failed, 1, "connect ECONNREFUSED"},
      {:pi_catalog_provider_failed, :opencode_go, {:probe_failed, 7, "000"}},
      {:no_pi_catalog, %{opencode_go: {:probe_failed, 7, "000"}}},
      {:no_opencode_catalog,
       %{
         "first" => %{"status" => nil, "message" => "ECONNREFUSED"},
         "second" => %{"status" => nil, "message" => "ETIMEDOUT"}
       }}
    ]

    for reason <- connection_failures do
      set_failure.(reason)
      assert {^models, :stale} = ModelCatalog.get(@host, "codex", catalog)
      settled.()
      assert :counters.get(attempts, 1) == baseline_attempts
    end

    unrelated_failures = [
      {:probe_failed, 7, "permission denied"},
      {:probe_failed, 1, "catalog request failed: invalid request"},
      {:probe_failed, 1, "could not read the credential: missing"},
      {:http_status, 503, "provider unavailable"},
      {:no_pi_catalog, %{}},
      {:no_opencode_catalog, %{}},
      {:no_opencode_catalog,
       %{
         "first" => %{"status" => nil, "message" => "ECONNREFUSED"},
         "second" => %{"status" => 503, "message" => "provider unavailable"}
       }},
      {:cursor_catalog_probe_failed, 1, "authentication required"},
      {:antigravity_catalog_unavailable, :no_listed_models}
    ]

    for {reason, index} <- Enum.with_index(unrelated_failures, 1) do
      set_failure.(reason)
      ModelCatalog.get(@host, "codex", catalog)
      await_fresh(catalog, "codex")
      settled.()
      assert :counters.get(attempts, 1) == baseline_attempts + index
    end
  end

  test "bare curl connection failures keep cached models and wait for the retry interval", ctx do
    ttl_ms = :timer.minutes(15)
    retry_ms = :timer.seconds(60)
    key = {@host, "codex"}
    attempts = :counters.new(1, [])
    {:ok, clock} = Agent.start_link(fn -> 0 end)
    {:ok, failing?} = Agent.start_link(fn -> false end)

    on_exit(fn ->
      for agent <- [clock, failing?], Process.alive?(agent), do: Agent.stop(agent)
    end)

    sh = fn command ->
      if codex_catalog_command?(command) do
        :counters.add(attempts, 1, 1)

        if Agent.get(failing?, & &1),
          # Pi and named local OpenAI probes leave curl's stderr uncaptured.
          # curl -w still returns the bare HTTP status trailer when connection fails.
          do: {"000", 7},
          else: ctx.codex_sh.(command)
      else
        ctx.codex_sh.(command)
      end
    end

    catalog =
      start_catalog(ctx,
        sh: sh,
        ttl_ms: ttl_ms,
        now: fn -> Agent.get(clock, & &1) end
      )

    await_fresh(catalog, "codex")
    {models, :fresh} = ModelCatalog.get(@host, "codex", catalog)
    assert :counters.get(attempts, 1) == 1

    Agent.update(failing?, fn _ -> true end)
    Agent.update(clock, fn _ -> ttl_ms end)
    assert {^models, :stale} = ModelCatalog.get(@host, "codex", catalog)

    settled = fn attempted_at ->
      await(fn ->
        state = :sys.get_state(catalog)
        cache = state.entries[key]

        not cache.refreshing and cache.attempted_at == attempted_at and
          state.background == nil and :queue.is_empty(state.pending)
      end)
    end

    settled.(ttl_ms)
    assert :sys.get_state(catalog).entries[key].reason == {:probe_failed, 7, "000"}

    assert :counters.get(attempts, 1) == 2

    for elapsed <- [0, div(retry_ms, 2), retry_ms - 1] do
      Agent.update(clock, fn _ -> ttl_ms + elapsed end)
      assert {^models, :stale} = ModelCatalog.get(@host, "codex", catalog)
      settled.(ttl_ms)
      assert :counters.get(attempts, 1) == 2
    end

    Agent.update(failing?, fn _ -> false end)
    Agent.update(clock, fn _ -> ttl_ms + retry_ms end)
    assert {^models, :stale} = ModelCatalog.get(@host, "codex", catalog)

    await_fresh(catalog, "codex")
    assert {^models, :fresh} = ModelCatalog.get(@host, "codex", catalog)
    assert :counters.get(attempts, 1) == 3
  end

  defp flush(message) do
    receive do
      ^message -> flush(message)
    after
      0 -> :ok
    end
  end

  defp serve_credential_kind(parent, answering?) do
    receive do
      {:"$gen_call", from, {:kind, :openai}} ->
        send(parent, :kind_requested)
        if Agent.get(answering?, & &1), do: GenServer.reply(from, :subscription)
        serve_credential_kind(parent, answering?)
    end
  end

  defp claude_probe?(command), do: Enum.any?(command, &String.contains?(&1, "api.anthropic.com"))

  defp codex_probe?(command) do
    line = Enum.join(command, " ")

    String.contains?(line, "api.openai.com") or
      String.contains?(line, "token=$(node -e")
  end

  # Four probes race into one mailbox and each caller wants a different one, so a
  # record this call skipped goes BACK — it is the next call's evidence. Dropping
  # it made every assertion below depend on the order the four refresh Tasks
  # happened to finish in: whichever probe reported first was eaten by whichever
  # call came first, and the one that actually wanted it then waited out its
  # second for a message that no longer existed ("no codex probe command was
  # constructed"). Stable on an idle box, ordinary on a loaded one.
  defp probe_command!(harness, dest \\ nil, skipped \\ []) do
    receive do
      {:probe, command} = record ->
        matches_harness? =
          case harness do
            :claude -> claude_probe?(command)
            :codex -> codex_probe?(command)
          end

        matches_dest? =
          case dest do
            nil -> true
            :local -> hd(command) == "sh"
            name -> Enum.member?(command, name)
          end

        if matches_harness? and matches_dest? do
          requeue(skipped)
          command
        else
          probe_command!(harness, dest, [record | skipped])
        end
    after
      1_000 ->
        requeue(skipped)
        flunk("no #{harness} probe command was constructed")
    end
  end

  defp requeue(skipped), do: skipped |> Enum.reverse() |> Enum.each(&send(self(), &1))

  defp codex_catalog_command?(command) do
    Enum.any?(command, fn argument ->
      is_binary(argument) and
        String.contains?(argument, "https://chatgpt.com/backend-api/codex/models")
    end)
  end

  defp start_catalog(ctx, overrides \\ []) do
    name = Keyword.get(overrides, :name, unique_name(:catalog))

    opts =
      [
        name: name,
        base_dir: ctx.base_dir,
        db: ctx.db,
        claude_fetch: ctx.claude_fetch,
        sh: ctx.codex_sh,
        # These tests exercise catalog derivation with synthetic and fixture ids.
        # Claude keeps the provider response intact; the installed client decides
        # whether an exact requested id is runnable.
        credential_status: fn _provider -> :onboarded end,
        credential_kind: fn _provider -> :subscription end
      ]
      |> Keyword.merge(overrides)

    start_supervised!(%{id: name, start: {ModelCatalog, :start_link, [opts]}})
    name
  end

  defp credential_fact(db, host, provider) do
    assert {:ok, %{fact_id: fact_id}} =
             Tightbeam.DB.transaction(db, fn txn ->
               Tightbeam.ConditionFacts.file_in_txn(txn, %{
                 kind: "credential-present",
                 scope: "#{host}:#{provider}",
                 origin: "process:tightbeam"
               })
             end)

    fact_id
  end

  defp await_fresh(catalog, harness, host \\ @host) do
    await(fn -> ModelCatalog.get(host, harness, catalog) |> elem(1) == :fresh end)
  end

  # Check-side poll: 4,000 tries at 5 ms is a 20 s budget. Callers that hold a
  # setup-side window pass their own count.
  defp await(fun, attempts \\ 4_000)

  defp await(fun, attempts) when attempts > 0 do
    if fun.() do
      :ok
    else
      Process.sleep(5)
      await(fun, attempts - 1)
    end
  end

  describe "claude provider inventory" do
    test "keeps every provider model and both Fable 5.1 vendor identities", ctx do
      fetch = fn "/v1/models?limit=100", _headers ->
        {:ok,
         JSON.encode!(%{
           "data" => [
             context_variant_model("claude-fable-5-1"),
             context_variant_model("claude-fable-5-1[1m]"),
             context_variant_model("claude-sonnet-4-6")
           ]
         })}
      end

      catalog = start_catalog(ctx, claude_fetch: fetch)

      await_fresh(catalog, "claude")
      {claude, :fresh} = ModelCatalog.get(@host, "claude", catalog)

      assert Enum.map(claude, &{&1.family, &1.context}) == [
               {"claude-fable-5-1", nil},
               {"claude-fable-5-1", "1m"},
               {"claude-sonnet-4-6", nil}
             ]

      assert {:ok, %{entry: %{family: "claude-fable-5-1", context: "1m"}}} =
               ModelCatalog.route(
                 @host,
                 "claude",
                 Model.new("claude-fable-5-1", context: "1m", effort: "high"),
                 catalog
               )
    end

    test "does not impose a compiled local-client allowlist", ctx do
      catalog = start_catalog(ctx)

      await_fresh(catalog, "claude")
      {claude, :fresh} = ModelCatalog.get(@host, "claude", catalog)
      families = claude |> Enum.map(& &1.family) |> Enum.uniq()

      assert "claude-haiku-4-5-20251001" in families
      assert "claude-opus-5" in families
      assert "claude-fable-5" in families
      assert "claude-sonnet-4-6" in families

      # Removing the admission filter must not flatten the provider metadata:
      # efforts survive intact, including the distinction between tiered and
      # untiered models.
      sonnet_5 = Enum.find(claude, &(&1.family == "claude-sonnet-5"))

      assert MapSet.new(sonnet_5.efforts) ==
               MapSet.new(["low", "medium", "high", "xhigh", "max"])

      # …and an untiered model keeps its empty list, so "intact" is not read as
      # "non-empty" and the two cases stay distinguishable.
      haiku = Enum.find(claude, &(&1.family == "claude-haiku-4-5-20251001"))
      assert haiku.efforts == []
    end

    # Where a substitution WOULD live: `Model.parse_ref/1` is the only transform
    # between a vendor identifier and what reaches session/set_config_option. If
    # someone maps a refused model onto an accepted one, it happens here, and
    # this goes red.
    #
    # It also pins the rule that made the two suffix vocabularies collide: a
    # bracket in a VENDOR identifier is a context variant, never one of our
    # reasoning levels. Read as an effort, `claude-fable-5[1m]` would lose its
    # 1M window and send `1m` to the effort control.
    test "the vendor ref transform splits context, never effort, and never rewrites the model" do
      for refused <- ~w(claude-fable-5 claude-opus-5 fable) do
        assert Model.parse_ref(refused) == Model.new(refused),
               "#{refused} was rewritten — a substitution has been introduced"

        assert Model.parse_ref("#{refused}[1m]") == Model.new(refused, context: "1m"),
               "#{refused}[1m] did not pass through with only its context split off"
      end

      # A bracket that happens to spell one of our effort levels is STILL the
      # vendor's field, not ours. Reading it as an effort is the whole defect.
      assert Model.parse_ref("claude-sonnet-5[high]") ==
               Model.new("claude-sonnet-5", context: "high")

      assert Model.parse_ref("claude-sonnet-5[high]").effort == nil

      # And nothing renders our effort back into the vendor identifier.
      assert "claude-sonnet-5" ==
               Model.to_ref(Model.new("claude-sonnet-5", effort: "high"))
    end
  end

  describe "credential-present re-derivation (O4/I5/AC4)" do
    for {status, reason} <- [
          {{:needs_onboarding, :missing}, {:needs_onboarding, :missing}},
          {{:unavailable, :timeout}, {:credential_status_unavailable, :timeout}}
        ] do
      test "#{elem(reason, 0)} retries after one minute and refreshes immediately on credential-present",
           ctx do
        failure_status = unquote(Macro.escape(status))
        reason = unquote(Macro.escape(reason))
        retry_ms = :timer.seconds(60)
        parent = self()
        {:ok, clock} = Agent.start_link(fn -> 0 end)
        {:ok, credential} = Agent.start_link(fn -> failure_status end)

        log =
          capture_log(fn ->
            catalog =
              start_catalog(ctx,
                now: fn -> Agent.get(clock, & &1) end,
                credential_status: fn
                  :anthropic ->
                    status = Agent.get(credential, & &1)
                    send(parent, {:credential_probe, status})
                    status

                  _provider ->
                    {:needs_onboarding, :missing}
                end
              )

            expected = {[], {:unavailable, reason}}
            assert_receive {:credential_probe, ^failure_status}, 2_000
            await(fn -> ModelCatalog.get(@host, "claude", catalog) == expected end)

            settled = fn ->
              await(fn ->
                state = :sys.get_state(catalog)

                not Enum.any?(state.entries, fn {_key, cache} -> cache.refreshing end) and
                  state.background == nil and :queue.is_empty(state.pending)
              end)
            end

            # A harness that borrows this sign-in asked for its status as well.
            settled.()
            flush({:credential_probe, failure_status})

            Agent.update(clock, fn _ -> retry_ms - 1 end)
            assert ModelCatalog.get(@host, "claude", catalog) == expected
            assert ModelCatalog.get(catalog)[{@host, "claude"}] == []
            settled.()

            refute_received {:credential_probe, _}

            Agent.update(clock, fn _ -> retry_ms end)
            assert ModelCatalog.get(@host, "claude", catalog) == expected
            assert_receive {:credential_probe, ^failure_status}, 2_000

            # Drain the retry before delivering the credential event. Time stays
            # fixed at the retry boundary and no read drives the forced probe.
            await(fn ->
              cache = :sys.get_state(catalog).entries[{@host, "claude"}]
              not cache.refreshing and cache.attempted_at == retry_ms
            end)

            Agent.update(credential, fn _ -> :onboarded end)
            ModelCatalog.credential_present(@host, :anthropic, catalog)
            assert_receive {:credential_probe, :onboarded}, 2_000
            await_fresh(catalog, "claude")

            assert {:ok, %{harness: "claude"}} =
                     ModelCatalog.route(
                       @host,
                       "claude",
                       Model.new("claude-sonnet-5", effort: "high"),
                       catalog
                     )
          end)

        warning = "model catalog claude on #{@host} refresh degraded: #{inspect(reason)}"
        assert length(:binary.matches(log, warning)) == 1
      end
    end

    # The PUSH: the wired edge itself. A credential commit files the
    # `credential-present` fact, whose recognition re-derives NOW — proven by the
    # derivation probe running with no `get/3` (no read) ever forcing it. The
    # probe (a claude `/v1/models` fetch) runs ONLY past the credential gate, so
    # its arrival is the signal that a re-derivation started from the recognition.
    test "the credential-present recognition re-derives with no read, and is provider-scoped",
         ctx do
      test_pid = self()

      claude_generation =
        start_supervised!(%{
          id: unique_name(:claude_generation),
          start: {Agent, :start_link, [fn -> 0 end]}
        })

      codex_generation =
        start_supervised!(%{
          id: unique_name(:codex_generation),
          start: {Agent, :start_link, [fn -> 0 end]}
        })

      probing_fetch = fn
        "/v1/models?limit=100" = path, headers ->
          generation = Agent.get_and_update(claude_generation, fn n -> {n + 1, n + 1} end)
          send(test_pid, {:catalog_generation, :claude, generation})
          ctx.claude_fetch.(path, headers)

        path, headers ->
          ctx.claude_fetch.(path, headers)
      end

      probing_codex = fn command ->
        if inspect(command) =~ "chatgpt.com" or inspect(command) =~ "api.openai.com" do
          generation = Agent.get_and_update(codex_generation, fn n -> {n + 1, n + 1} end)
          send(test_pid, {:catalog_generation, :codex, generation})
        end

        ctx.codex_sh.(command)
      end

      catalog =
        start_catalog(ctx,
          ttl_ms: :timer.minutes(15),
          now: fn -> 0 end,
          credential_status: fn _provider -> :onboarded end,
          claude_fetch: probing_fetch,
          sh: probing_codex
        )

      # Recovery from needs_onboarding remains covered by the preceding pull-backstop
      # test. This provider-scope test starts settled, so every later generation is
      # owned by the credential-present action below.
      await_fresh(catalog, "claude")
      await_fresh(catalog, "codex")

      claude_before = Agent.get(claude_generation, & &1)
      codex_before = Agent.get(codex_generation, & &1)
      assert claude_before == 1
      assert codex_before == 1

      # The wired recognition fires with no get/3 afterward. The sys call is only
      # a mailbox barrier: once it returns, the preceding cast has been handled.
      ModelCatalog.credential_present(@host, :anthropic, catalog)
      barrier_state = :sys.get_state(catalog, 60_000)

      claude_after = claude_before + 1
      assert_receive {:catalog_generation, :claude, ^claude_after}, 60_000
      assert Agent.get(claude_generation, & &1) == claude_after

      # Provider-scoped: an anthropic recognition re-derives the harness that
      # spends anthropic (claude) only. A wrongly launched Codex task is either
      # still marked refreshing at the barrier or has advanced its generation.
      refute get_in(barrier_state, [:entries, {@host, "codex"}, :refreshing])
      assert Agent.get(codex_generation, & &1) == codex_before
    end

    # F2 regression: a credential-present arriving WHILE a derive is in flight
    # must still re-derive once that derive completes — on the SUCCESS path too,
    # not only on error. Without the fix the {:ok} handler dropped the pending
    # recheck, so a credential replaced mid-derive stayed stale until the TTL.
    test "a credential-present mid-derive re-derives after a successful completion (recheck honored)",
         ctx do
      test_pid = self()

      gate =
        start_supervised!(%{
          id: unique_name(:gate),
          start: {Agent, :start_link, [fn -> false end]}
        })

      count =
        start_supervised!(%{id: unique_name(:count), start: {Agent, :start_link, [fn -> 0 end]}})

      gated_fetch = fn path, headers ->
        n = Agent.get_and_update(count, fn c -> {c + 1, c + 1} end)
        send(test_pid, {:fetch_started, n})
        # Hold ONLY the first derive open, so a credential-present can land while
        # it is in flight; later derives pass straight through.
        if n == 1, do: await(fn -> Agent.get(gate, & &1) end, 400)
        ctx.claude_fetch.(path, headers)
      end

      catalog =
        start_catalog(ctx,
          credential_status: fn _provider -> :onboarded end,
          claude_fetch: gated_fetch
        )

      # Derive #1 (boot) is in flight and blocked.
      assert_receive {:fetch_started, 1}, 60_000

      # A credential-present lands while #1 is in flight -> recheck is set.
      ModelCatalog.credential_present(@host, :anthropic, catalog)

      # Release #1; it completes {:ok}. The recheck must force derive #2 — the
      # success path honoring it, symmetric with the error path.
      Agent.update(gate, fn _ -> true end)
      assert_receive {:fetch_started, 2}, 60_000
    end

    # A production reproduction showed a clean one-shot
    # ceremony, yet placement refused with `:in_progress` MINUTES after `status`
    # read onboarded. `credential_status/2` returns `:in_progress` only while the
    # onboarding lease stands (credentials.ex), and `finish_onboard` clears the
    # lease on completion — so the refusal minutes later is the CATALOG holding
    # the during-ceremony `{:needs_onboarding, :in_progress}` under the full TTL,
    # not a live status. The credential-present recognition must make placement
    # usable immediately, whatever needs_onboarding sub-reason was cached.
    test "placement is usable right after the recognition, even when the cached refusal was :in_progress",
         ctx do
      present? =
        start_supervised!(%{
          id: unique_name(:present),
          start: {Agent, :start_link, [fn -> false end]}
        })

      status = fn _provider ->
        if Agent.get(present?, & &1), do: :onboarded, else: {:needs_onboarding, :in_progress}
      end

      catalog =
        start_catalog(ctx,
          ttl_ms: :timer.minutes(15),
          now: fn -> 0 end,
          credential_status: status
        )

      opus_high = Model.new("claude-opus-5", effort: "high")

      # During the ceremony the catalog cached the lease's `:in_progress`, so
      # placement refuses — naming the catalog, on the stale reason.
      await(fn ->
        match?(
          {:error,
           %Unroutable{
             cause: :no_catalog,
             health: [{"claude", {:unavailable, {:needs_onboarding, :in_progress}}}]
           }},
          ModelCatalog.route(@host, "claude", opus_high, catalog)
        )
      end)

      # Ceremony completes: lease cleared, credential live. The wired recognition
      # fires; the clock never moves, so nothing but the fact drives this.
      Agent.update(present?, fn _ -> true end)
      ModelCatalog.credential_present(@host, :anthropic, catalog)

      # Placement succeeds NOW — within derivation latency, not a TTL later.
      await(fn -> match?({:ok, _}, ModelCatalog.route(@host, "claude", opus_high, catalog)) end)
    end

    # The injector seam (O4's mechanism half): the gateway `on_credential_present`
    # hook credentials.ex invokes at commit success. It files the durable
    # `credential-present` fact AND pokes the catalog, so placement becomes usable
    # within T_derive — exactly the end-to-end effect once O1 wires the one-line
    # invocation at finish_onboard (O1 owns the trigger-point; this proves the
    # mechanism against the published on_credential_present/1 contract).
    test "the gateway on_credential_present hook files the fact and makes placement usable",
         ctx do
      # The fact-filing transaction also writes a lifecycle event, so the full
      # schema is needed, not just the condition_facts table.
      Tightbeam.Schema.ensure_all(ctx.db)

      present? =
        start_supervised!(%{
          id: unique_name(:present),
          start: {Agent, :start_link, [fn -> false end]}
        })

      status = fn _provider ->
        if Agent.get(present?, & &1), do: :onboarded, else: {:needs_onboarding, :missing}
      end

      catalog =
        start_catalog(ctx,
          ttl_ms: :timer.minutes(15),
          now: fn -> 0 end,
          credential_status: status
        )

      opus_high = Model.new("claude-opus-5", effort: "high")

      await(fn ->
        match?(
          {:error, %Unroutable{cause: :no_catalog}},
          ModelCatalog.route(@host, "claude", opus_high, catalog)
        )
      end)

      # Credential commits; the hook fires with the provider (as O1's finish_onboard will).
      Agent.update(present?, fn _ -> true end)
      hook = Gateway.credential_present_hook(ctx.db, @host, catalog)
      assert hook.(:anthropic) == :ok

      # The durable transition fact is filed for {host, provider}, by the substrate...
      assert %{scope: "testhost:anthropic", origin: "process:tightbeam"} =
               Tightbeam.ConditionFacts.latest(ctx.db, "credential-present", "#{@host}:anthropic")

      # ...and placement is usable within T_derive, no restart, no TTL wait.
      await(fn -> match?({:ok, _}, ModelCatalog.route(@host, "claude", opus_high, catalog)) end)
    end

    # F1 (build-to-spec): the re-derivation is a NAMED PRODUCTION that RECOGNIZES
    # the credential-present fact (Tightbeam.Productions.CatalogRederive), never an
    # imperative refresh. Proof it is fact-driven, not the imperative refusal
    # I5/N2 decline: recognition re-derives ONLY when the fact is present — its
    # LHS gates on the durable fact. An imperative design would re-derive
    # regardless of the fact; this does not (refute below), and does once the
    # fact is filed (assert below).
    test "CatalogRederive re-derives only when the credential-present fact is present (fact-driven)",
         ctx do
      Tightbeam.Schema.ensure_all(ctx.db)
      test_pid = self()

      claude_generation =
        start_supervised!(%{
          id: unique_name(:claude_generation),
          start: {Agent, :start_link, [fn -> 0 end]}
        })

      probing_fetch = fn
        "/v1/models?limit=100" = path, headers ->
          generation = Agent.get_and_update(claude_generation, fn n -> {n + 1, n + 1} end)
          send(test_pid, {:catalog_generation, :claude, generation})
          ctx.claude_fetch.(path, headers)

        path, headers ->
          ctx.claude_fetch.(path, headers)
      end

      catalog =
        start_catalog(ctx,
          ttl_ms: :timer.minutes(15),
          now: fn -> 0 end,
          credential_status: fn _provider -> :onboarded end,
          claude_fetch: probing_fetch
        )

      await_fresh(catalog, "claude")
      claude_before = Agent.get(claude_generation, & &1)
      assert claude_before == 1

      # No credential-present fact exists: recognizing a fact id that names none
      # reads no row, so the LHS does NOT match and recognition is a no-op — NO
      # re-derivation. The sys call is a mailbox barrier, so unchanged generation
      # and refreshing state prove the no-match action did nothing without a
      # timing-based negative receive.
      assert :ok = Tightbeam.Productions.CatalogRederive.recognize(ctx.db, catalog, 999_999)
      no_match_state = :sys.get_state(catalog, 60_000)
      refute get_in(no_match_state, [:entries, {@host, "claude"}, :refreshing])
      assert Agent.get(claude_generation, & &1) == claude_before

      # File the credential-present fact; recognizing its id re-derives — and the
      # {host, provider} come FROM the fact, not the caller. The FACT is the
      # trigger and the source.
      {:ok, %{fact_id: fact_id}} =
        Tightbeam.DB.transaction(ctx.db, fn txn ->
          Tightbeam.ConditionFacts.file_in_txn(txn, %{
            kind: "credential-present",
            scope: "#{@host}:anthropic",
            origin: "process:tightbeam"
          })
        end)

      assert :ok = Tightbeam.Productions.CatalogRederive.recognize(ctx.db, catalog, fact_id)
      _matching_barrier = :sys.get_state(catalog, 60_000)

      claude_after = claude_before + 1
      assert_receive {:catalog_generation, :claude, ^claude_after}, 60_000
      assert Agent.get(claude_generation, & &1) == claude_after
    end
  end

  test "superseded and absent-cache refresh failures log sanitized causes without payload leakage",
       ctx do
    catalog =
      start_catalog(ctx,
        ttl_ms: :timer.minutes(15),
        now: fn -> 0 end,
        credential_status: fn _provider -> :onboarded end
      )

    await_fresh(catalog, "claude")

    superseded_log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(
          catalog,
          {:catalog_result, {@host, "claude"}, 999,
           {:catalog_refresh, {@host, "claude"}, {:error, {:timeout, "secret-superseded-token"}}}}
        )

        _ = :sys.get_state(catalog, 60_000)
      end)

    assert superseded_log =~ "model catalog claude on #{@host} superseded refresh failed:"
    assert superseded_log =~ "timeout"
    refute superseded_log =~ "secret-superseded-token"

    absent_key = {"absent-host", "claude"}

    absent_log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(
          catalog,
          {:catalog_result, absent_key, 0,
           {:catalog_refresh, absent_key, {:error, {:closed, "secret-absent-token"}}}}
        )

        _ = :sys.get_state(catalog, 60_000)
        await(fn -> :sys.get_state(catalog, 60_000).background == nil end)
      end)

    assert absent_log =~
             "model catalog claude on absent-host refresh failed with absent cache entry:"

    assert absent_log =~ "closed"
    refute absent_log =~ "secret-absent-token"
  end

  defp await(_fun, 0), do: flunk("condition did not become true")
  defp unique_name(label), do: String.to_atom("#{label}_#{System.unique_integer([:positive])}")

  defp fixture_json(name), do: name |> fixture_body() |> JSON.decode!()

  defp fixture_body(name) do
    @fixtures
    |> Path.join(name)
    |> File.read!()
    |> String.split("\n")
    |> Enum.drop_while(&String.starts_with?(&1, "//"))
    |> Enum.join("\n")
  end
end
