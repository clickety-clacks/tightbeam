defmodule Tightbeam.Gateway do
  @moduledoc """
  Assembles the gateway's runtime children, builds the command handlers, and
  implements prompt delivery and turn execution. Startup admits the base,
  prepares persisted state, and wires the lane runner and HTTP endpoint.

  See `Tightbeam.Application` for root supervision and
  `docs/ARCHITECTURE.md` for the generated child order.
  """

  @identity_staleness_interval_ms :timer.minutes(5)

  alias Tightbeam.{
    AdapterCoordinator,
    AttachmentDelivery,
    AdminProjection,
    Archetypes,
    Assets,
    Artifacts,
    ArtifactContent,
    Assignments,
    ConditionFacts,
    FactProducers,
    CriticalLeases,
    Placement,
    DB,
    Devices,
    AttestFileCheck,
    ErrorDiagnostic,
    Escalation,
    EventLog,
    Harness,
    HarnessHealth,
    HarnessProcess,
    HarnessSwitchContext,
    HarklightAgentActions,
    HarklightSend,
    HarklightWakes,
    Identity,
    Idempotency,
    LaneManager,
    Ledger,
    Model,
    ModelCatalog,
    NoticeBatcher,
    Org,
    Projection,
    Rails,
    Rules,
    Roles,
    Schema,
    StartupPhase,
    SentinelSupervisor,
    SentinelSubscriptions,
    Sentinels,
    SessionPoAssociations,
    DeliveryResponsibilities,
    Spinup,
    StaleTurnSettlement,
    StateResources,
    SubagentMarkers,
    Supervision,
    TerminalCredentialFailure,
    Unroutable,
    UserAccounts,
    Wakes,
    WorkspaceCleanup,
    WorkItems,
    WorkState
  }

  alias Tightbeam.Acp.Adapter
  alias Tightbeam.DB.Txn
  alias Tightbeam.FeatureFlags
  alias Tightbeam.SteeredMessages
  alias Tightbeam.Harness.Route
  alias Tightbeam.Wire.Payloads
  require Logger

  @harness_handoff_message_limit 16
  @harness_handoff_byte_limit 16_000
  @harness_handoff_content_limit 1_200
  @harness_handoff_attachment_limit 4
  @harness_handoff_metadata_limit 120
  @harness_switch_compactor_attempt_ms 45_000
  @harness_switch_compactor_open_ms 15_000
  @harness_switch_compactor_checkout_ms 10_000
  @harness_switch_compactor_timeout_ms 30_000
  @harness_switch_compactor_close_timeout_ms 5_000

  defmodule EffortRearmRace do
    @moduledoc false
    defexception message: "effort rearm snapshot changed"
  end

  @typedoc "Gateway config (gateway.ts GatewayConfig)."
  @type config :: %{
          base_dir: String.t(),
          cwd: String.t(),
          port: non_neg_integer(),
          default_harness: atom(),
          default_model: Model.t(),
          max_live_sessions_per_user: pos_integer() | nil,
          prod_limit: non_neg_integer(),
          escalation_decision_deadline_ms: pos_integer(),
          critical_lease_hard_cap_ms: pos_integer(),
          onboarding_lease_ms: pos_integer(),
          credentials_directory: String.t() | nil
        }

  @doc """
  The wire/adapter children to append after Tightbeam.Application's base
  children. Also ensure the complete production schema,
  mint + persist the cliToken and gateway.json (mode 0600) in base_dir, and
  install the CLI bin.
  """
  @spec children(config()) :: [Supervisor.child_spec() | {module(), term()}]
  def children(config) do
    preflight!(config)

    children_after_preflight(config)
  end

  @doc false
  @spec children_after_preflight(config()) :: [Supervisor.child_spec() | {module(), term()}]
  def children_after_preflight(config) do
    DB.startup_wait(fn ->
      {children, bind_owner} = build_runtime(config, :standalone, fn _ -> [] end)
      :ok = bind_owner.()
      children
    end)
  end

  @doc false
  @spec runtime_after_preflight(config(), (map() -> list())) ::
          {[Supervisor.child_spec() | {module(), term()}], (-> :ok)}
  def runtime_after_preflight(config, extra_children \\ fn _ -> [] end),
    do: DB.startup_wait(fn -> build_runtime(config, :prepared, extra_children) end)

  @doc false
  def prepare_store_and_law!(config, before_schema \\ fn -> :ok end) do
    StartupPhase.run(:prepare_store_and_law, fn ->
      db = Map.get(config, :db, Tightbeam.DB)
      :ok = DB.assert_base_admitted!(db, config.base_dir)
      Tightbeam.FirstRunTour.init_identity!(config.base_dir, db)
      before_schema.()
      schema_opts = Map.take(config, [:provider_accounts_enabled]) |> Map.to_list()
      :ok = Schema.ensure_all(db, schema_opts)
      :ok = Tightbeam.Identity.remove_obsolete_briefing_placeholder!(config.base_dir)
      _ = Tightbeam.Identity.RailScopeMigration.run!(config.base_dir, db)
      load_law!(config)
      :ok
    end)
  end

  @doc false
  def enable_row_wait_recognition(db) do
    StartupPhase.run(:enable_row_wait_recognition, fn -> Wakes.activate_wait_recognition(db) end)
  end

  defp build_runtime(config, preparation, extra_children) do
    db = Map.get(config, :db, Tightbeam.DB)
    owner = GenServer.whereis(db)
    # The handler and lane closures need the same DB that this composition
    # root admitted. `served_snapshot/4` uses it to read session-scoped state.
    blob_options =
      Tightbeam.ArtifactBlobStore.options(config.base_dir, config[:artifact_blob_options] || [])
      |> Keyword.put(:db, db)

    config =
      Map.merge(config, %{
        db: db,
        artifact_blob_store: Keyword.fetch!(blob_options, :name),
        artifact_blob_root: Keyword.fetch!(blob_options, :root),
        artifact_blob_secondary_roots: Keyword.fetch!(blob_options, :secondary_roots)
      })

    if preparation == :standalone do
      :ok = prepare_store_and_law!(config, fn -> validate_provisioning!(config) end)
    end

    {cli_token, cli_bin, defaults} =
      StartupPhase.run(:provision_gateway, fn -> provision_gateway!(config, preparation) end)

    # Before any Harklight child below can run the Agent.
    :ok = Tightbeam.HarklightConnection.adopt(db, config.base_dir)

    # Bubble recognition stays outside the lane transaction; it can enqueue
    # turns and therefore must not run synchronously inside LaneManager.
    on_terminal = fn _session_key, seq ->
      Tightbeam.HarnessHealth.reconcile_delivered_turn(db, seq)
      Tightbeam.Productions.BubbleSweeper.recognize(seq)
    end

    handler_table =
      config
      |> Map.put(:db, db)
      |> Map.put(:cli_bin, cli_bin)
      |> handlers()

    :ok = Tightbeam.FilingRemedy.install_handlers(db, handler_table)

    runner = turn_runner(Map.put(config, :db, db))

    if preparation == :standalone, do: :ok = enable_row_wait_recognition(db)

    StartupPhase.run(:recover_legacy_work, fn ->
      :ok = Supervision.close_retired_holder_assignments(db)

      case Supervision.drain_legacy_inactivity_wakes(db) do
        :ok -> :ok
        {:error, error} -> raise error
      end
    end)

    adapter_config = config |> Map.put(:cli_bin, cli_bin) |> Map.put(:db, db)
    adapter_context = fn key -> Placement.adapter_context(adapter_config, key) end

    adapter_opts = fn {harness, _, host} = key, context ->
      config = Map.merge(adapter_config, Map.new(context))

      with {:ok, opts} <- Placement.adapter_opts(config, key) do
        run = config[:sh_out] || (&Tightbeam.Harness.Support.system_cmd_out/1)
        Harness.check_launch(Harness.module!(harness), opts, host, run)
      end
    end

    socket_deps = %{
      db: db,
      handlers: handler_table,
      firehose_hub: Tightbeam.Firehose.Hub,
      defaults: defaults
    }

    capacity_enabled = Map.get(config, :provider_accounts_enabled, false)

    router_deps =
      Map.merge(socket_deps, %{
        base_dir: config.base_dir,
        artifact_blob_store: config.artifact_blob_store,
        cli_token: cli_token,
        diagnostic_scope: config[:diagnostic_scope] || %{},
        session_status: fn session_key -> session_status(session_key, db, config) end,
        provider_accounts_enabled: capacity_enabled,
        adapter_coordinator: Tightbeam.AdapterCoordinator,
        setup_readiness: fn ->
          readiness =
            Tightbeam.Readiness.summary(config, Tightbeam.ModelCatalog, Archetypes.all())

          %{ready: readiness.runnable?, lines: Tightbeam.Readiness.render(readiness, config)}
        end
      })

    # EDGE half of the heal trigger. Off the coordinator's process: the sweep
    # opens transactions and broadcasts, and the coordinator must never block on
    # either (adapter checkouts queue behind it). Idempotence is durable — one
    # probe per (hold, token) — so an at-least-once, unordered invocation is safe.
    # The configured delivery dependencies, forwarded to every prompt wake: a
    # wake consumer never constructs or substitutes its own delivery config.
    delivery_config = [
      lane_manager: config[:lane_manager] || Tightbeam.LaneManager
    ]

    deliver = fn wake ->
      target_gate =
        if is_binary(wake.target_role),
          do: %{target_role: wake.target_role},
          else: nil

      deliver_prompt(
        wake.session_key,
        wake.origin,
        wake.prompt,
        [
          db: db,
          wake_id: wake.wake_id,
          sender: wake.origin,
          target_gate: target_gate,
          role_ref: wake.target_role,
          fire_wake_in_txn: wake.origin == "process:tightbeam"
        ] ++ delivery_config
      )
    end

    # A rest-for-one restart reuses these child specs without recomposing the
    # gateway. Bind the replacement owner before the runtime starts serving.
    bind_owner = fn ->
      StartupPhase.run(:bind_database_owner, fn ->
        if GenServer.whereis(db) != owner do
          :ok = Tightbeam.FilingRemedy.install_handlers(db, handler_table)
        end

        :ok = Tightbeam.Recognition.activate(db)
      end)
    end

    (credential_children(config, db) ++
       [
         {ModelCatalog,
          base_dir: config.base_dir,
          db: db,
          account_writer_config: if(FeatureFlags.account_writers?(config), do: config)},
         {Tightbeam.Retention, db: db},
         if(Tightbeam.DiagnosticExpiry.enabled?(), do: {Tightbeam.DiagnosticExpiry, db: db}),
         {WorkspaceCleanup, config: Map.put(config, :db, db)},
         {Tightbeam.ArtifactBlobStore, blob_options},
         if(Tightbeam.PeopleMessages.enabled?(), do: Tightbeam.PeopleReadiness),
         {Task, fn -> DB.owed_work(fn -> HarnessHealth.resume_other_routes(db) end) end},
         {Tightbeam.Firehose.Hub, name: Tightbeam.Firehose.Hub, db: db}
       ] ++
       extra_children.(adapter_config) ++
       [
         # Ahead of Supervision and Bandit deliberately: both can reach a check-tier
         # statute, and the episode writer must already own the ordering before the first
         # evaluation runs. Explicitly a child rather than lazily started — a lazy start
         # would let a missing spec here go unnoticed in production forever.
         {Tightbeam.RailEpisodes, name: Tightbeam.RailEpisodes},
         # Ahead of Bandit for the same reason: the hook seam posts to the wire,
         # so the window's writer must own the ordering before the first
         # observation can arrive.
         {Tightbeam.TurnObservations, name: Tightbeam.TurnObservations},
         # R8: retain listener evidence across Wakes and Bandit restarts.
         {Tightbeam.ListenerLifecycle, []},
         {Tightbeam.Wakes,
          db: db,
          deliver: deliver,
          delivery_opts: delivery_config,
          internal_consumers: %{
            "rate_limit_reset" => &Tightbeam.RateLimitReset.release(db, &1)
          },
          identity_staleness_check: fn -> emit_identity_staleness_alarm(db) end,
          identity_staleness_interval_ms: @identity_staleness_interval_ms,
          name: Tightbeam.WakeScheduler},
         {Tightbeam.FileHandleWatch, db: db},
         {Tightbeam.HarklightReceipts, db: db},
         {Tightbeam.HarklightBounces, db: db, runner: Map.get(config, :harklight_bounce_runner)},
         {Tightbeam.HarklightWakes,
          db: db,
          child_opts: [base_dir: config.base_dir, cli_path: Path.join(cli_bin, "tightbeam")]},
         {Tightbeam.HarklightSendRecovery,
          db: db, runner: Map.get(config, :harklight_send_runner)},
         HarklightWakes.focus_watcher(
           db: db,
           child_opts: [base_dir: config.base_dir, cli_path: Path.join(cli_bin, "tightbeam")]
         ),
         if(FeatureFlags.read(:coordinator_hold_decisions_enabled),
           do: {Tightbeam.CoordinatorHoldDecisions, db: db}
         ),
         {Tightbeam.Spinup.Flight, name: Tightbeam.Spinup.Flight},
         {DynamicSupervisor, strategy: :one_for_one, name: Tightbeam.AdapterSupervisor},
         {Tightbeam.RunningModel, db: db, name: Tightbeam.RunningModel},
         {Tightbeam.AdapterCoordinator,
          adapter_sup: Tightbeam.AdapterSupervisor,
          adapter_context: adapter_context,
          adapter_opts: adapter_opts,
          db: db,
          name: Tightbeam.AdapterCoordinator},
         {Tightbeam.Productions.BubbleSweeper, db: db},
         {Tightbeam.PathNotes,
          db: db, stat_config: Map.take(config, [:file_stat, :ssh_executable])},
         {Tightbeam.LaneManager,
          db: db,
          lane_sup: Tightbeam.LaneSupervisor,
          task_sup: Tightbeam.TurnTaskSupervisor,
          runner: runner,
          terminal_publisher: terminal_publisher(db),
          on_terminal: on_terminal,
          before_turn: &apply_pending_runtime_changes(config, db, &1),
          provider_accounts_enabled: Map.get(config, :provider_accounts_enabled, false),
          name: Tightbeam.LaneManager},
         {Tightbeam.HolderProd.Scheduler, db: db},
         {Tightbeam.HarnessHealth.RecoveryScheduler,
          db: db,
          base_dir: config.base_dir,
          task_sup: Tightbeam.TurnTaskSupervisor,
          name: Tightbeam.HarnessHealth.RecoveryScheduler},
         {Tightbeam.SentinelSupervisor,
          db: db, base_dir: config.base_dir, cli_bin: Path.join(cli_bin, "tightbeam")},
         Tightbeam.ListenerLifecycle.listener_spec(
           [plug: {Tightbeam.Wire.Router, router_deps}, port: config.port] ++
             if(Application.get_env(:tightbeam, :loopback_only, false),
               do: [ip: {127, 0, 0, 1}],
               else: []
             )
         ),
         # After the listener: the relay reads through the gateway's own endpoint.
         HarklightWakes.decision_relay(
           db: db,
           base_dir: config.base_dir,
           cli: Path.join(cli_bin, "tightbeam")
         )
       ])
    |> Enum.reject(&is_nil/1)
    |> then(&{&1, bind_owner})
  end

  defp provision_gateway!(config, preparation) do
    db = config.db

    if preparation == :prepared do
      # Recheck admission immediately before writing the descriptor and CLI.
      :ok = DB.assert_base_admitted!(db, config.base_dir)
      validate_provisioning!(config)
    end

    warn_missing_installed_kungfu(config.base_dir)
    :ok = AdminProjection.bootstrap_served(db, config.base_dir)
    :ok = TerminalCredentialFailure.reconcile_all(db)

    :ok = Assignments.audit_review_item_conflicts(db)

    gateway_path = Path.join(config.base_dir, "gateway.json")

    cli_token =
      with {:ok, encoded} <- File.read(gateway_path),
           {:ok, %{"cliToken" => token}} <- JSON.decode(encoded),
           true <- is_binary(token) and token != "" do
        token
      else
        _ -> "tbc_" <> (:crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false))
      end

    # R5: round-trip the OWNED pid so the lifecycle `stop` verb can SIGTERM this
    # exact process by identity — no Erlang node, no cookie, no handshake. The
    # identity is the TRIPLE pid + command + START TIME, all captured now (the VM
    # is up by the time this runs) and all re-checked before any signal. The pid
    # alone is a reusable name, and pid + command is still not an identity: a
    # LATER process can carry the same command line (a second gateway started the
    # same way), and only the start time tells this process apart from such a
    # successor.
    # Keep the node field for descriptor readers, including developer nodes.
    # `cliToken` is preserved (read above); `port`/`node`/`ownedPid`/
    # `ownedCommand`/`ownedStart` are overwritten every boot.
    owned_pid = System.pid()

    File.write!(
      gateway_path,
      JSON.encode!(%{
        port: config.port,
        cliToken: cli_token,
        node: System.get_env("RELEASE_NODE"),
        ownedPid: owned_pid,
        ownedCommand: ps_field(owned_pid, "command"),
        ownedStart: ps_field(owned_pid, "lstart")
      })
    )

    File.chmod!(gateway_path, 0o600)
    provision_host_endpoints(db, config, cli_token)
    cli_bin = install_cli_bin(config.base_dir)
    defaults = defaults(config, db)
    :ok = Tightbeam.FirstRunTour.ensure(db, defaults)

    {cli_token, cli_bin, defaults}
  end

  defp validate_provisioning!(config) do
    prod_limit = Map.get(config, :prod_limit, 3)

    unless is_integer(prod_limit) and prod_limit >= 0 do
      raise ArgumentError, "prod_limit must be an integer >= 0"
    end

    File.mkdir_p!(config.base_dir)
  end

  @doc """
  Check harness and identity readiness before the production store is created.

  Returns WHICH harnesses are installed, not merely that one is: the defaults a
  fresh org runs on are derived from what the box actually has, and throwing
  that away is why a codex-only machine defaulted to claude and claude-sonnet-5
  (the operator, 2026-08-04).
  """
  @spec preflight(config()) :: {:ok, [atom()]} | {:error, {:no_harness_cli, String.t()}}
  def preflight(config) do
    with {:ok, installed} <- harness_binary_readiness(config) do
      # Readiness only. Identity writes require the persistent DB's admission
      # and occur in Boot or guarded direct Gateway composition, not here.
      {:ok, installed}
    end
  end

  @doc "Raise for every preflight refusal; used by callers that require bang semantics."
  @spec preflight!(config()) :: [atom()]
  def preflight!(config) do
    case preflight(config) do
      {:ok, installed} -> installed
      {:error, {:no_harness_cli, message}} -> raise message
    end
  end

  defp credential_children(config, db) do
    Enum.map(Placement.hosts(config.base_dir, db), fn {machine, host} ->
      credential_child(config, db, machine, host)
    end)
  end

  defp credential_child(config, db, machine, host) do
    opts =
      [
        name: Tightbeam.Credentials.server(machine),
        provider_accounts_db: if(Tightbeam.ProviderAccounts.enabled?(), do: db),
        provider_accounts_registration:
          if(machine != Placement.local_host_name(), do: {host.base_dir, host.ssh}),
        base_dir: host.base_dir,
        credentials_directory: Map.get(config, :credentials_directory),
        staging_base_dir: config.base_dir,
        machine: machine,
        ssh: host.ssh,
        gate: fn _provider -> :ok end,
        stop: fn provider -> stop_provider_runtime(provider, machine) end,
        commit_shared_home: fn key, commit ->
          AdapterCoordinator.commit_credential_home(AdapterCoordinator, key, commit)
        end,
        park_edge: Tightbeam.CommandEdge.request_to(Tightbeam.AdapterCoordinator),
        # A harness that rechecks its credential verifies it in place; any
        # other harness restarts its runtime on the new credential.
        start: fn provider, kind ->
          if Tightbeam.Credentials.recheck_supported?(provider),
            do: Tightbeam.Credentials.verify_banked_credential(config, provider, machine, kind),
            else: start_provider_runtime(provider, kind, machine)
        end,
        resume: fn _provider -> :ok end,
        capture_sessions: fn provider ->
          capture_credential_sessions(db, provider, machine)
        end,
        publish_sessions: fn captured, transition ->
          publish_credential_sessions(db, captured, transition)
        end,
        on_credential_present: credential_present_hook(db, machine),
        on_login_home_present: login_home_present_hook(db, machine),
        onboarding_lease_ms: config.onboarding_lease_ms,
        log_event: fn kind, subject, detail ->
          Tightbeam.EventLog.lifecycle(db, kind, subject, detail)
        end
      ]
      |> maybe_put_credential_runner(config)

    %{
      id: {Tightbeam.Credentials, machine},
      start: {Tightbeam.Credentials, :start_link, [opts]}
    }
  end

  @doc """
  The `on_credential_present/1` hook wired into the credential lifecycle owner
  (`credential_child/4`), invoked by `credentials.ex` at onboarding-commit
  success with the committed provider. On a credential commit for
  `{machine, provider}` it files the substrate-observed `credential-present`
  condition-fact — the durable transition record (I5) — via a plain transaction
  (never `Wakes.fire_matching`, which targets sessions), then POST-COMMIT hands
  the fact to the `CatalogRederive` production, which recognizes it and
  re-derives the catalog. The credential code triggers the PRODUCTION, never
  `ModelCatalog` directly — that is the I5 line. Public and parameterized by the
  catalog server so the injector is exercisable without driving a full ceremony;
  the fact is best-effort (a dropped edge self-heals via the catalog's TTL
  sweep), so a filing error is logged, not raised into the commit.
  """
  @spec credential_present_hook(DB.server(), String.t(), GenServer.server()) :: (atom() -> :ok)
  def credential_present_hook(db, machine, catalog \\ ModelCatalog) do
    fn provider -> file_credential_present(db, machine, provider, catalog, :staged) end
  end

  @doc false
  def login_home_present_hook(db, machine) do
    fn provider ->
      wire = Harness.account_module(provider).wire_name()
      file_credential_present(db, machine, provider, ModelCatalog, {:login_home, wire})
    end
  end

  defp file_credential_present(db, machine, provider, catalog, source) do
    scope = "#{machine}:#{provider}"

    contained(scope, fn ->
      case DB.transaction_then(
             db,
             fn txn ->
               fact =
                 ConditionFacts.file_in_txn(txn, %{
                   kind: "credential-present",
                   scope: scope,
                   origin: "process:tightbeam"
                 })

               case source do
                 {:login_home, wire} ->
                   TerminalCredentialFailure.resolve_login_home_in_txn(
                     txn,
                     machine,
                     wire,
                     provider,
                     fact.fact_id
                   )

                 :staged ->
                   :ok
               end

               fact
             end,
             fn txn, fact ->
               Tightbeam.Wakes.row_commit_in_txn(txn, [])
               {fact, ConditionFacts.recognize_in_txn(txn, fact.fact_id)}
             end,
             fallback: fn fact -> {fact, []} end,
             retry_deliveries: true,
             data_kind: "condition-fact-recognition",
             data_transitions: fn _txn, fact -> {{fact, []}, [], [fact.fact_id]} end
           ) do
        {:ok, {%{fact_id: fact_id}, deliveries}} ->
          # A matching wait yields {:condition_batch_ready, _}; only
          # complete_deliveries/2 leaves those to the scheduler, which the
          # nudge then wakes.
          contained(scope, fn ->
            ConditionFacts.complete_deliveries(db, deliveries)
            Tightbeam.Wakes.nudge_matching(Tightbeam.WakeScheduler, fact_id)
          end)

          Tightbeam.Productions.CatalogRederive.recognize(db, catalog, fact_id)

        other ->
          Logger.error("credential-present fact for #{scope} not filed: #{inspect(other)}")
      end
    end)

    :ok
  end

  # The fact is best-effort and must never raise into the sign-in commit.
  defp contained(scope, fun) do
    fun.()
  rescue
    error ->
      Logger.error(
        "credential-present fact for #{scope} crashed and was contained: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )
  catch
    kind, reason ->
      Logger.error(
        "credential-present fact for #{scope} failed and was contained: " <>
          inspect({kind, reason})
      )
  end

  defp start_credential_child(config, db, machine, previous_host, host) do
    # The LOCAL credential server is boot-owned, and Placement.hosts/1 forces
    # the synthetic local entry regardless of the registry — re-registering the
    # gateway's own hostname must never replace it (a foreign base_dir plus a
    # non-nil ssh here wedges every local spawn until restart, fail-closed).
    if machine == Placement.local_host_name() do
      :ok
    else
      start_remote_credential_child(config, db, machine, previous_host, host)
    end
  end

  defp start_remote_credential_child(config, db, machine, previous_host, host) do
    supervisor = Map.get(config, :credential_supervisor, Tightbeam.RuntimeSupervisor)
    child = credential_child(config, db, machine, host)

    case Supervisor.start_child(supervisor, child) do
      {:ok, _pid} ->
        :ok

      {:error, {:already_started, _pid}} ->
        if same_credential_host?(previous_host, host) do
          :ok
        else
          replace_credential_child(supervisor, child, machine)
        end

      {:error, :already_present} ->
        replace_credential_child(supervisor, child, machine)

      {:error, reason} ->
        raise "failed to start credential server for host #{machine}: #{inspect(reason)}"
    end
  end

  defp same_credential_host?(nil, _host), do: false

  defp same_credential_host?(previous, current),
    do: previous.base_dir == current.base_dir and previous.ssh == current.ssh

  defp replace_credential_child(supervisor, child, machine) do
    with :ok <- Supervisor.terminate_child(supervisor, child.id),
         :ok <- Supervisor.delete_child(supervisor, child.id),
         {:ok, _pid} <- Supervisor.start_child(supervisor, child) do
      :ok
    else
      {:error, reason} ->
        raise "failed to start credential server for host #{machine}: #{inspect(reason)}"
    end
  end

  defp maybe_put_credential_runner(opts, config) do
    opts = if config[:sh], do: Keyword.put(opts, :sh, config.sh), else: opts
    if config[:sh_out], do: Keyword.put(opts, :sh_out, config.sh_out), else: opts
  end

  defp provision_opts(config), do: if(config[:sh], do: [sh: config.sh], else: [])

  defp endpoint_failure_message(:advertised_url_missing, machine) do
    "#{machine} is registered, but this gateway has no advertised url, so nothing on #{machine} " <>
      "can reach it: set TIGHTBEAM_ADVERTISED_URL to an address #{machine} can dial, restart the " <>
      "gateway, and re-run assimilate"
  end

  defp endpoint_failure_message(:cli_token_missing, machine) do
    "#{machine} is registered, but this gateway's own gateway.json carries no cliToken, so no " <>
      "endpoint could be written for it"
  end

  # Satellites registered before this boot — including every host assimilated
  # before the endpoint file existed, and every host whose org token has since
  # been rotated — are re-provisioned here, so the operator shell heals without a
  # ceremony. Best effort by construction: an unreachable satellite is a logged
  # fact, never a failed boot.
  # The gateway resolves its DB owner once at boot (`Map.get(config, :db, ...)`);
  # handler-scoped functions that were only ever handed `config` resolve it the
  # same way rather than reaching for the global name directly.
  defp gateway_db(config), do: Map.get(config, :db, Tightbeam.DB)

  # One `ps` field of our own OS pid, for the descriptor's identity triple
  # (`ownedPid` + `ownedCommand` + `ownedStart`). The `stop` verb re-derives these
  # exact fields with the same command (`LC_ALL=C ps -ww -o <field>= -p <pid>`)
  # and signals ONLY on a full match, so neither a pid the OS has recycled onto an
  # unrelated process nor a LATER process that happens to share our command line
  # is mis-signalled — a successor cannot also share our start time.
  #
  # LC_ALL=C is load-bearing, not tidiness: `lstart` is locale-formatted on macOS
  # (measured on a test host — LC_TIME=de_DE.UTF-8 renders "Fr.  4 Sep. 23:20:39 2026"
  # for the same instant the C locale renders "Fri Sep  4 23:20:39 2026"). The
  # writer here and the `stop` shim both force C so they compare one spelling; an
  # operator shell in another locale must not be able to refuse a valid stop.
  #
  # nil (ps failed) writes JSON null, which the stop path treats as a refusal —
  # never a fall-through to a node-based stop.
  defp ps_field(pid, field) do
    case System.cmd("ps", ["-ww", "-o", field <> "=", "-p", pid],
           env: [{"LC_ALL", "C"}],
           stderr_to_stdout: true
         ) do
      {out, 0} ->
        case String.trim(out) do
          "" -> nil
          value -> value
        end

      # ps exits 1 when no process matches: an ordinary absence.
      {_out, 1} ->
        nil

      {_out, status} ->
        Logger.warning("process inspection ps exited #{status}")
        nil
    end
  rescue
    # `ps` off PATH (System.cmd raises :enoent) must not crash the boot. A nil
    # field makes the `stop` verb refuse rather than mis-signal — the safe
    # degradation, never a fall-through to a node-based stop.
    exception ->
      Logger.warning(
        "process inspection could not run ps (#{ErrorDiagnostic.log_summary(:error, exception)})"
      )

      nil
  end

  defp provision_host_endpoints(db, config, cli_token) do
    config.base_dir
    |> Placement.hosts(db)
    |> Enum.each(fn {name, host} ->
      opts = [token: cli_token] ++ provision_opts(config)

      result =
        try do
          Placement.provision_endpoint(config.base_dir, name, host, opts)
        rescue
          error ->
            {:error,
             ErrorDiagnostic.exception(error, __STACKTRACE__,
               operation: "provision_endpoint",
               origin: "gateway"
             )}
        end

      with {:error, reason} <- result do
        EventLog.lifecycle(db, "endpoint_not_provisioned", name, provision_detail(name, reason))
      end
    end)
  end

  # A raised provisioning step keeps its exception type in the durable detail
  # and its redacted stack in the log, instead of the bare message alone.
  defp provision_detail(name, %{"exception" => %{"type" => type} = raised} = node) do
    Logger.warning("endpoint #{name} was not provisioned: #{JSON.encode!(node)}")

    case raised["message"] do
      message when is_binary(message) -> "#{message} (#{type})"
      message -> "#{JSON.encode!(message)} (#{type})"
    end
  end

  defp provision_detail(_name, reason) when is_binary(reason) or is_atom(reason),
    do: to_string(reason)

  defp provision_detail(_name, reason), do: inspect(reason)

  defp harness_binary_readiness(config) do
    results =
      Enum.map(Harness.all(), fn module ->
        {module.id(), Placement.harness_binary_probe(module.id(), config, boot?: true)}
      end)

    cond do
      Enum.any?(results, fn {_harness, result} -> match?({:ok, _}, result) end) ->
        # REPORT THE ONES THAT FAILED, even though another succeeded. This used
        # to return :ok the moment ANY harness probed, discarding the rest — so
        # a codex installed as a `.js` with a `#!/usr/bin/env node` shebang, on a
        # box where node is not on the default PATH, was INSTALLED and
        # UNRUNNABLE and boot said nothing. The org then reported it as merely
        # un-onboarded, and the truth surfaced during OAuth as
        # `{:provider_runtime_start_failed, %{failed: [%{reason: :degraded}]}}`
        # — a credential written to disk and a verification that could never
        # pass (a production session, 2026-08-04). Present and runnable are two
        # different facts; probing both and reporting one is the house defect.
        for {harness, {:error, reason}} <- results,
            not Harness.not_installed?(Harness.module!(harness), reason) do
          Logger.warning(
            "harness #{harness} CANNOT RUN: " <>
              describe_probe_failure(reason) <>
              " — no session will be placed on it until this is fixed."
          )
        end

        {:ok, for({harness, {:ok, _}} <- results, do: harness)}

      Enum.all?(results, fn {_harness, result} -> harness_cli_absent?(result) end) ->
        binaries = Enum.map_join(Harness.all(), " or ", &"`#{&1.cli_binary()}`")

        {:error,
         {:no_harness_cli,
          "Tight Beam cannot start because no usable harness CLI is installed. " <>
            "That is expected on a fresh machine. Install a registered harness CLI " <>
            "(#{binaries}), ensure it is on PATH, " <>
            "then start Tight Beam again. Run `tightbeam doctor` to check this machine."}}

      true ->
        detail =
          Enum.map_join(results, "; ", fn {harness, result} ->
            reason =
              case result do
                {:error, :not_found} -> "not found"
                {:error, {:exec_failed, exec_detail}} -> "exec failed: #{exec_detail}"
                {:error, %{code: code, message: message}} -> "#{code}: #{message}"
              end

            "#{harness}: #{reason}"
          end)

        raise "no usable harness CLI is installed (#{detail}). Resolve the reported executable problems, then run `tightbeam doctor`."
    end
  end

  defp describe_probe_failure(:not_found), do: "its CLI is not on PATH"

  defp describe_probe_failure({:exec_failed, detail}),
    do: "its CLI is on PATH but failed to execute (#{String.trim(detail)})"

  defp describe_probe_failure(%{message: message}), do: message

  defp describe_probe_failure(other), do: inspect(other)

  defp harness_cli_absent?({:error, :not_found}), do: true

  defp harness_cli_absent?(
         {:error, %{code: "cursor_cli_integrity_mismatch", reason: :not_found}}
       ),
       do: true

  defp harness_cli_absent?(_result), do: false

  @doc """
  Install the pinned ACP adapters for every registered harness on the local host.

  Called from the readiness task at boot (see application.ex for why this is not
  deferred to a session spawn). Never raises: a provisioning failure is logged and
  reported by the readiness summary, not fatal.
  """
  @spec install_local_adapters(config()) :: :ok
  def install_local_adapters(config) do
    local = Placement.local_host_name()

    for module <- Harness.all() do
      credential_status = fn provider -> local_credential_status(provider, local) end

      # Nothing is installed for a harness that borrows its sign-ins: its own
      # launch checks for its program and for a key it can use.
      unless Harness.borrows_sign_ins?(module) or
               Harness.optional_unconfigured?(module, credential_status) do
        case Tightbeam.Spinup.ensure_ready(config, module.id(), local, db: gateway_db(config)) do
          :ok ->
            :ok

          {:error, denial} ->
            Logger.warning(
              "adapter provisioning for #{module.wire_name()} on #{local} did not complete: " <>
                denial.message
            )
        end
      end
    end

    :ok
  end

  defp local_credential_status(provider, host) do
    server = Tightbeam.Credentials.server(host)

    try do
      case GenServer.whereis(server) do
        nil -> {:unavailable, :credential_server_unavailable}
        _pid -> Tightbeam.Credentials.status(provider, server)
      end
    catch
      :exit, reason ->
        unless match?({:noproc, _}, reason) do
          Logger.warning(
            "credential status read failed (#{ErrorDiagnostic.log_summary(:exit, reason)})"
          )
        end

        {:unavailable, :credential_server_unavailable}
    end
  end

  defp handler_specs(config) do
    db = Map.get(config, :db, Tightbeam.DB)

    assignment_change = fn assignment_id, from ->
      emit_assignment_change(db, assignment_id, from)
    end

    item_change = fn work_item_id, kind -> emit_item_change(db, work_item_id, kind) end

    route_harklight = fn call, run ->
      HarklightAgentActions.route_request(
        db,
        principal_caller(db, call)[:owner_user_id],
        call,
        run
      )
    end

    people_dispatch = fn call ->
      relay = FeatureFlags.read(:people_message_relay_session)
      Tightbeam.PeopleMessages.dispatch(db, call, relay)
    end

    %{
      {"assess_attachments", []} => fn call ->
        case {call[:principal], Org.get(db, call.session_key)} do
          {{:user, user_id}, %{} = session} ->
            client_message_id =
              Map.get(call.params, :client_message_id, call.params["clientMessageId"])

            asset_ids = Map.get(call.params, :asset_ids, call.params["assetIds"])

            if is_binary(client_message_id) and is_list(asset_ids) do
              case AttachmentDelivery.assess(
                     db,
                     config.base_dir,
                     user_id,
                     session,
                     client_message_id,
                     asset_ids
                   ) do
                {:ok, result} -> result
                {:error, result} -> result
              end
            else
              %{
                code: "invalid_message",
                message: "attachment assessment requires a message ID and asset IDs"
              }
            end

          _ ->
            %{
              code: "assessment-unavailable",
              message: AttachmentDelivery.assessment_unavailable_message()
            }
        end
      end,
      {"post", ["message.created", "session.updated"]} => fn call ->
        p = call.params

        with {:ok, attachments} <- canonical_post_attachments(Map.get(p, :attachments)),
             {:ok, submitter} <- canonical_submitter(Map.get(p, :submitter)) do
          case validate_post_attachments(db, config, call, attachments) do
            :ok ->
              submitter = post_submitter(db, call, submitter)

              outcome =
                deliver_prompt(call.session_key, call.origin, p.content,
                  db: db,
                  device_id: p.device_id,
                  client_message_id: p.client_message_id,
                  attachments: attachments,
                  submitter: submitter,
                  human_post: true,
                  creator_session_key: call.session_key,
                  queue_when_busy: true,
                  lane_manager: config[:lane_manager] || Tightbeam.LaneManager
                )

              if outcome in [:appended, :queued, :duplicate] do
                receipt =
                  human_post_receipt(db, call.session_key, p.device_id, p.client_message_id)

                legacy_result =
                  if outcome in [:appended, :queued],
                    do: %{ack: p.client_message_id},
                    else: %{dedupe: "duplicate"}

                Map.merge(legacy_result, %{
                  outcome: if(outcome == :duplicate, do: "duplicate", else: "recorded"),
                  session_key: call.session_key,
                  device_id: p.device_id,
                  client_message_id: p.client_message_id,
                  message_id: receipt.message_id,
                  turn_seq: receipt.turn_seq
                })
              else
                %{dedupe: to_string(outcome)}
              end

            {:error, :invalid_asset} ->
              %{code: "invalid_message", message: "attachment asset is unavailable"}

            {:over_limit, offending_asset_ids} ->
              %{
                code: "attachment_over_limit",
                message: "This file exceeds the delivery limit.",
                max_deliverable_attachment_bytes: AttachmentDelivery.max_deliverable_bytes(),
                offending_asset_ids: offending_asset_ids
              }
          end
        else
          :error ->
            %{
              code: "invalid_message",
              message: "attachments must be canonical attachment references"
            }

          {:error, :submitter} ->
            %{
              code: "invalid_message",
              message: "submitter must contain nullable identity and displayName strings"
            }
        end
      end,
      {"wake",
       ["wake.scheduled", "wake.canceled", "wake.fired", "message.created", "session.updated"]} =>
        fn call ->
          p = call.params

          cond do
            is_binary(p[:cancel_wake_id]) ->
              cancel_wake_result(db, call, p.cancel_wake_id)

            not (is_binary(p[:prompt]) and p.prompt != "") ->
              %{code: "invalid", message: "a wake must carry a prompt"}

            Map.has_key?(p, :class) and not (is_binary(p[:class]) and p[:class] != "") ->
              %{code: "invalid", message: "--class requires a class name"}

            not valid_cron_request?(p) ->
              %{
                code: "invalid",
                message:
                  "cron requires a five-field schedule and cannot be combined with another trigger"
              }

            not valid_reresolve?(p) ->
              %{code: "invalid", message: "reresolve lineage requires seed and rung"}

            is_binary(p[:condition_scope]) and not is_binary(p[:condition_kind]) ->
              %{code: "invalid", message: "--when-scope requires --when-fact"}

            is_binary(p[:condition_kind]) and is_nil(p[:after_ms]) and is_nil(p[:at]) ->
              %{
                code: "invalid",
                message: "a condition wake requires a fallback (--fallback-after / --at)"
              }

            not valid_wait_request_shape?(p) ->
              %{
                code: "invalid",
                message:
                  "--predicate and --after-turn are exclusive; each requires --assignment, and dependency waits require a fallback"
              }

            not wake_principal_allowed?(db, call) ->
              %{code: "unknown_caller"}

            true ->
              case call[:txn] do
                %DB.Txn{} = txn -> wake_result_in_txn(config, txn, call)
                _ -> wake_result(config, db, call)
              end
          end
        end,
      {"condition", ["condition_fact.filed", "wake.fired", "message.created", "session.updated"]} =>
        fn call ->
          p = call.params

          cond do
            not (is_binary(p[:kind]) and p.kind != "") ->
              %{code: "invalid", message: "a condition fact requires a kind"}

            # `work-blocked`/`work-unblocked` assert an authority's judgment
            # over a session (spec production-machine-v1 §Standing facts): the
            # scope must be a session, and the caller must sit ABOVE it in the
            # spawnedBy lineage, or be its owner (user or admin). ConditionFacts
            # itself refuses the substrate; this seam refuses the unauthorized.
            p.kind in ~w(work-blocked work-unblocked) and
                not work_block_authority?(db, call, p[:scope]) ->
              %{
                code: "not_authorized",
                message:
                  "#{p.kind} may only be asserted by the scope session's lineage " <>
                    "above it or its owner, over an existing session scope"
              }

            true ->
              scheduler = Map.get(config, :wake_scheduler, Tightbeam.WakeScheduler)

              case ConditionFacts.file_idempotent_with_effect(
                     db,
                     scheduler,
                     %{
                       kind: p.kind,
                       scope: p[:scope],
                       origin: call.origin,
                       principal: Map.get(call, :principal),
                       payload: p[:payload],
                       owner_user_id:
                         wait_owner_user_id_in_txn_for_db(db, Map.get(call, :principal)),
                       idempotency_key: p[:idempotency_key]
                     },
                     call
                   ) do
                {{:error, error}, _filed?} ->
                  error

                {fact, filed?} ->
                  fact =
                    if is_map(fact) and is_integer(fact[:fact_id]) do
                      fact
                      |> Map.put(:message, ConditionFacts.recorded_message(fact))
                      |> Map.put(
                        :condition_wake_hint,
                        ConditionFacts.wake_hint(fact.kind, fact.scope)
                      )
                    else
                      fact
                    end

                  if call[:firehose_effect_requested],
                    do: {:firehose_effect, fact, filed?},
                    else: fact
              end
          end
        end,
      {"facts-read", []} => fn call -> facts_read_result(db, call) end,
      {"fact-demand", []} => fn call ->
        prefixes = call.params[:kind_prefixes] || []

        if is_list(prefixes) and Enum.all?(prefixes, &(is_binary(&1) and &1 != "")),
          do: FactProducers.demand(db, prefixes),
          else: %{code: "invalid", message: "--kind-prefix requires nonempty strings"}
      end,
      {"fact-producer-claim", []} => fn call ->
        p = call.params
        FactProducers.claim(db, p[:producer], p[:kinds], p[:live_for_ms])
      end,
      {"fact-producers", []} => fn _call -> FactProducers.list(db) end,
      {"memento-set", []} => fn call -> Tightbeam.Mementos.__handle__(db, "memento-set", call) end,
      {"mementos", []} => fn call -> Tightbeam.Mementos.__handle__(db, "mementos", call) end,
      {"artifact-record", ["artifact.recorded"]} => fn call ->
        Tightbeam.ArtifactCapture.record(
          db,
          Map.put(call, :artifact_base_dir, config[:base_dir]),
          config
        )
      end,
      {"artifact-content-tombstone", []} => fn call ->
        case config[:artifact_blob_store] do
          nil ->
            %{code: "artifact_store_unavailable"}

          store ->
            who =
              case call.principal do
                {kind, id} -> "#{kind}:#{id}"
                nil -> "organization:#{call.origin}"
              end

            case ArtifactContent.tombstone(
                   db,
                   store,
                   call.params[:sha256],
                   who,
                   call.params[:reason]
                 ) do
              {:ok, metadata} ->
                %{tombstone: metadata}

              {:error, :enoent} ->
                %{code: "not_found", message: "unknown blob SHA-256"}

              {:error, reason} ->
                %{
                  code: "artifact_tombstone_failed",
                  message: "could not tombstone blob: #{inspect(reason)}"
                }
            end
        end
      end,
      {"artifact-content-fetch", []} => fn call ->
        Tightbeam.ArtifactContent.fetch_call(db, call, config)
      end,
      {"artifact-content-capacity", []} => fn _call ->
        Tightbeam.ArtifactContent.capacity(config)
      end,
      {"artifact-content-promote", ["artifact.custody_pinned"]} => fn call ->
        Tightbeam.ArtifactContent.promote_call(db, call, config)
      end,
      {"workspace-cleanup", []} => fn call ->
        owner = principal_caller(db, call)[:owner_user_id]
        admin? = admin_caller?(db, call)
        p = call.params

        case p[:action] do
          "status" ->
            rows =
              WorkspaceCleanup.statuses(
                db,
                if(admin?, do: nil, else: owner || ""),
                config,
                if(is_binary(p[:session_key]), do: p.session_key)
              )

            %{cleanups: rows}

          "retry" ->
            session = Org.get(db, p[:session_key])

            cond do
              not is_binary(p[:session_key]) or p[:session_key] == "" ->
                %{code: "invalid", message: "retry requires a retired session key"}

              is_nil(session) or session.state != "retired" ->
                %{code: "cleanup_not_found", message: "no retired session cleanup for that key"}

              not admin? and (is_nil(owner) or owner != session.owner_user_id) ->
                %{
                  code: "forbidden",
                  message: "only the session owner or an admin may retry cleanup"
                }

              true ->
                WorkspaceCleanup.retry(db, p[:session_key], call.origin)
            end

          _ ->
            %{code: "invalid", message: "workspace-cleanup action must be status or retry"}
        end
      end,
      {"artifact-get", []} => fn call ->
        Artifacts.get(db, call.params[:artifact_id]) || %{code: "not_found"}
      end,
      {"people-send", []} => people_dispatch,
      {"people-update", []} => people_dispatch,
      {"people-reply", []} => people_dispatch,
      {"people-withdraw", []} => people_dispatch,
      {"people-status", []} => people_dispatch,
      {"people-collect", []} => people_dispatch,
      {"people-report", []} => people_dispatch,
      {"people-event", []} => people_dispatch,
      {"people-lookup", []} => people_dispatch,
      {"people-wait", []} => people_dispatch,
      {"harklight-capture", []} => fn call ->
        HarklightWakes.receive_agent_event(db, call)
      end,
      {"harklight-connect", []} => fn call ->
        HarklightAgentActions.connect(
          db,
          principal_caller(db, call)[:owner_user_id],
          call.params,
          config.base_dir
        )
      end,
      {"harklight-connect-status", []} => fn call ->
        HarklightAgentActions.connection_status(
          db,
          principal_caller(db, call)[:owner_user_id],
          call.params
        )
      end,
      {"harklight-default", []} => fn call ->
        HarklightAgentActions.set_default_command(
          db,
          principal_caller(db, call)[:owner_user_id],
          call.params
        )
      end,
      {"harklight-send", []} => fn call ->
        route_harklight.(call, fn call ->
          HarklightSend.send_request(db, call, runner: Map.get(config, :harklight_send_runner))
        end)
      end,
      {"harklight-progress", []} => fn call ->
        route_harklight.(call, fn call ->
          HarklightSend.change_request(db, call, "progress",
            runner: Map.get(config, :harklight_send_runner)
          )
        end)
      end,
      {"harklight-revise", []} => fn call ->
        route_harklight.(call, fn call ->
          HarklightSend.change_request(db, call, "revise",
            runner: Map.get(config, :harklight_send_runner)
          )
        end)
      end,
      {"harklight-retract", []} => fn call ->
        route_harklight.(call, fn call ->
          HarklightSend.change_request(db, call, "retract",
            runner: Map.get(config, :harklight_send_runner)
          )
        end)
      end,
      {"harklight-show", []} => fn call ->
        route_harklight.(call, fn call ->
          HarklightSend.show(db, call, runner: Map.get(config, :harklight_send_runner))
        end)
      end,
      {"harklight-settle", []} => fn call ->
        route_harklight.(call, fn call ->
          HarklightSend.settle(db, call, runner: Map.get(config, :harklight_send_runner))
        end)
      end,
      {"harklight-listener-restore", []} => fn call ->
        HarklightWakes.restore_listener(db, call, call.params[:handle])
      end,
      {"harklight-follow", []} => fn call ->
        route_harklight.(call, fn call ->
          Tightbeam.HarklightFollows.follow(db, call,
            runner: Map.get(config, :harklight_send_runner)
          )
        end)
      end,
      {"harklight-focus", []} => fn call ->
        HarklightWakes.focus_read(call, runner: Map.get(config, :harklight_send_runner))
      end,
      {"harklight-focus-subscribe", []} => fn call -> HarklightWakes.focus_subscribe(db, call) end,
      {"harklight-briefings-catchup", []} => fn call ->
        Tightbeam.HarklightBriefings.catchup(db, call, authorized: admin_caller?(db, call))
      end,
      {"harklight-retry", []} => fn call ->
        route_harklight.(call, fn call ->
          Tightbeam.HarklightWakes.retry_command(db, call)
        end)
      end,
      {"harklight-read", []} => fn call ->
        case call.params do
          %{message_id: _id} ->
            HarklightSend.read_item(db, call, runner: Map.get(config, :harklight_send_runner))

          _ ->
            HarklightAgentActions.read(db, call)
        end
      end,
      {"harklight-ack", []} => fn call ->
        HarklightAgentActions.acknowledge(db, call,
          runner: Map.get(config, :harklight_send_runner)
        )
      end,
      {"harklight-reply", []} => fn call ->
        HarklightAgentActions.reply(db, call, runner: Map.get(config, :harklight_send_runner))
      end,
      {"harklight-result", []} => fn call ->
        HarklightAgentActions.result(db, call, runner: Map.get(config, :harklight_send_runner))
      end,
      {"artifacts", []} => fn call -> %{artifacts: Artifacts.list(db, call.params)} end,
      {"rule-set", []} => fn call -> Tightbeam.SavedRules.command(db, "rule-set", call) end,
      {"rule-withdraw", []} => fn call ->
        Tightbeam.SavedRules.command(db, "rule-withdraw", call)
      end,
      {"rule-show", []} => fn call -> Tightbeam.SavedRules.command(db, "rule-show", call) end,
      {"rule", ["decision_request.ruled"]} => fn call ->
        Escalation.rule(db, call,
          authorized: admin_caller?(db, call),
          scheduler: Map.get(config, :wake_scheduler, Tightbeam.WakeScheduler)
        )
      end,
      {"waive", []} => fn call ->
        Escalation.waive(db, call,
          authorized: admin_caller?(db, call),
          scheduler: Map.get(config, :wake_scheduler, Tightbeam.WakeScheduler)
        )
      end,
      {"revoke-waiver", []} => fn call ->
        Escalation.revoke_waiver(db, call, authorized: admin_caller?(db, call))
      end,
      {"withdraw", ["decision_request.withdrawn"]} => fn call -> Escalation.withdraw(db, call) end,
      {"ask", ["decision_request.opened"]} => fn call -> Escalation.ask(db, call) end,
      {"answer", ["decision_request.answered"]} => fn call -> Escalation.answer(db, call) end,
      {"return", ["decision_request.returned"]} => fn call ->
        Escalation.return_request(db, call)
      end,
      {"operator-ask", ["decision_request.opened"]} => fn call ->
        Escalation.operator_ask(db, call)
      end,
      {"operator-rule", ["decision_request.ruled"]} => fn call ->
        Escalation.operator_rule(db, call,
          scheduler: Map.get(config, :wake_scheduler, Tightbeam.WakeScheduler)
        )
      end,
      {"operator-withdraw", ["decision_request.withdrawn"]} => fn call ->
        Escalation.operator_withdraw(db, call)
      end,
      {"decision-requests-catchup", []} => fn call ->
        Escalation.coordinator_catchup(db, call)
      end,
      {"decision-requests", []} => fn call ->
        case Escalation.list_status(call.params[:status]) do
          {:ok, status} ->
            caller = principal_caller(db, call)

            case Escalation.list(db, call, status,
                   owner_user_id: caller && caller.owner_user_id,
                   admin: admin_caller?(db, call)
                 ) do
              %{code: _} = error -> error
              %{decision_requests: _} = partial -> partial
              requests -> %{decision_requests: requests}
            end

          %{code: _} = err ->
            err
        end
      end,
      {"decision-request", []} => fn call ->
        caller = principal_caller(db, call)
        id = call.params[:request_id] || call.params[:request]

        request =
          case call.principal do
            {:session, _key} ->
              case Escalation.raw_by_id(db, id) do
                %{kind: "effort"} = exact ->
                  exact

                _ ->
                  Escalation.get(db, call, id,
                    owner_user_id: caller && caller.owner_user_id,
                    admin: admin_caller?(db, call)
                  )
              end

            _ ->
              Escalation.get(db, call, id,
                owner_user_id: caller && caller.owner_user_id,
                admin: admin_caller?(db, call)
              )
          end

        case {request, call.params[:harklight_briefings]} do
          {nil, _} ->
            %{code: "not_found", message: "decision request not found"}

          {%{code: _} = error, _} ->
            error

          {request, true} ->
            # An exact request read has no target session. The briefing lookup
            # uses the authenticated caller session and checks its principal.
            briefing_call = Map.put(call, :session_key, call[:transport_session_key])

            case Tightbeam.HarklightBriefings.associations(db, briefing_call, id) do
              {:ok, associations} ->
                %{decision_request: request, harklight_briefings: associations}

              {:error, code, message} ->
                %{code: code, message: message}
            end

          {request, _} ->
            %{decision_request: request}
        end
      end,
      {"approve-device", ["device.approved"]} =>
        admin_call_handler(db, fn call ->
          p = call.params
          d = Devices.approve_with_firehose(db, p.device_id, p[:user_id], call)
          %{approved: %{device_id: d.device_id, user_id: d.user_id, is_admin: d.is_admin}}
        end),
      {"deny-device", ["device.denied"]} =>
        admin_call_handler(db, fn call ->
          p = call.params
          Devices.deny_with_firehose(db, p.device_id, call)
          %{denied: p.device_id}
        end),
      {"revoke-device", ["device.revoked"]} =>
        admin_call_handler(db, fn call ->
          p = call.params
          Devices.revoke_with_firehose(db, p.device_id, call)
          %{revoked: p.device_id}
        end),
      {"host-env-set", ["host_env.updated"]} =>
        admin_call_handler(db, fn call ->
          p = call.params

          if Map.has_key?(p, :sentinel),
            do: sentinel_env_set(config, db, call),
            else: harness_env_set(db, call)
        end),
      {"host-env-list", []} =>
        admin_call_handler(db, fn call ->
          if Map.has_key?(call.params, :sentinel),
            do: sentinel_env_list(config, db, call),
            else: %{
              overlays:
                db
                |> StateResources.query_host_environment(call.params)
                |> Enum.map(&StateResources.host_environment/1)
            }
        end),
      {"host-env-unset", ["host_env.updated"]} =>
        admin_call_handler(db, fn call ->
          if Map.has_key?(call.params, :sentinel),
            do: sentinel_env_unset(config, db, call),
            else: harness_env_unset(db, call)
        end),
      {"sentinel-enable", []} =>
        admin_call_handler(db, fn call ->
          host = Placement.local_host_name()

          with {:ok, sentinel} <- Sentinels.resolve(config.base_dir, call.params[:name]),
               {:ok, result} <- Sentinels.enable(db, host, sentinel, call.origin) do
            :ok = SentinelSupervisor.reconcile(SentinelSupervisor, [sentinel.qualified])
            result
          else
            {:error, denial} -> denial
          end
        end),
      {"sentinel-disable", []} =>
        admin_call_handler(db, fn call ->
          host = Placement.local_host_name()

          case Sentinels.resolve(config.base_dir, call.params[:name]) do
            {:ok, sentinel} ->
              {:ok, result} = Sentinels.disable(db, host, sentinel)
              :ok = SentinelSupervisor.reconcile()
              result

            {:error, denial} ->
              denial
          end
        end),
      # Readable by any caller, like kungfu-list: names, states and shipped setup
      # text only, never a setting value, so doctor can report it from a session.
      {"sentinel-list", []} => fn call ->
        host = Placement.local_host_name()
        states = Sentinels.states(db, host)

        %{
          host: host,
          sentinels:
            config.base_dir
            |> Sentinels.declared()
            |> Map.fetch!(:sentinels)
            |> Enum.map(fn sentinel ->
              row = Map.get(states, sentinel.qualified, %{})

              %{
                sentinel: sentinel.qualified,
                state: Map.get(row, :state, "disabled"),
                requires: sentinel.requires,
                missing: Sentinels.missing_settings(db, host, sentinel),
                command_sha256: row[:command_sha256],
                started_at: row[:started_at],
                reason: row[:reason]
              }
            end),
          workspace_cleanup:
            WorkspaceCleanup.health(
              db,
              if(admin_caller?(db, call),
                do: nil,
                else: principal_caller(db, call)[:owner_user_id] || ""
              ),
              config
            ),
          setup: Sentinels.setup_all(config.base_dir, db, host)
        }
      end,
      {"sentinel-demand", []} => fn call ->
        prefixes = call.params[:kind_prefixes] || []

        if is_list(prefixes) and Enum.all?(prefixes, &(is_binary(&1) and &1 != "")) do
          SentinelSubscriptions.demand(db, prefixes, call, fn ->
            Sentinels.learned_events(config.base_dir)
          end)
        else
          %{code: "invalid", message: "--kind-prefix requires nonempty strings"}
        end
      end,
      {"sentinel-events", []} => fn _call ->
        %{events: Sentinels.learned_events(config.base_dir)}
      end,
      {"sentinel-post", []} => fn call ->
        p = call.params

        with {:ok, event} <- Sentinels.resolve_event(config.base_dir, p[:event]),
             {:ok, details} <- sentinel_post_details(event, p[:detail]),
             :ok <- sentinel_post_key(p[:key]),
             :ok <- sentinel_post_caller(call[:principal]) do
          scheduler = Map.get(config, :wake_scheduler, Tightbeam.WakeScheduler)

          {result, _filed?} =
            ConditionFacts.file_idempotent_with_effect(
              db,
              scheduler,
              %{
                kind: event.qualified,
                scope: details["scope"],
                origin: call.origin,
                principal: call[:principal],
                payload: details,
                sentinel_event: %{
                  qualified: event.qualified,
                  declaration: event,
                  details: details,
                  principal: call[:principal]
                },
                sentinel_launch: p[:launch],
                idempotency_key: p[:key]
              },
              call
            )

          case result do
            {:error, error} ->
              error

            fact ->
              %{
                event: fact,
                qualified_event: event.qualified,
                post_origin: sentinel_post_origin(db, fact)
              }
          end
        else
          {:error, denial} -> denial
          _ -> %{code: "invalid", message: "sentinel post requires an event, key and details"}
        end
      end,
      {"sentinel-subscribe", []} => fn call ->
        p = call.params

        with {:session, session_key} <- call[:principal],
             {:ok, event} <- Sentinels.resolve_event(config.base_dir, p[:event]),
             {:ok, where_pairs} <- sentinel_filter_pairs(p[:where]) do
          case DB.transaction(db, fn txn ->
                 SentinelSubscriptions.subscribe_in_txn(txn, session_key, event, where_pairs, %{
                   mode: p[:mode],
                   fallback_ms: p[:fallback_ms]
                 })
               end) do
            {:ok, result} -> result
            {:error, error} -> raise error
          end
        else
          {:error, denial} -> denial
          _ -> %{code: "not_authorized", message: "an active session is required to subscribe"}
        end
      end,
      {"sentinel-subscriptions", []} => fn call ->
        case call[:principal] do
          {:session, session_key} ->
            case DB.transaction(db, &SentinelSubscriptions.list_in_txn(&1, session_key)) do
              {:ok, subscriptions} -> %{subscriptions: subscriptions}
              {:error, error} -> raise error
            end

          _ ->
            %{
              code: "not_authorized",
              message: "an active session is required to list subscriptions"
            }
        end
      end,
      {"sentinel-unsubscribe", []} => fn call ->
        case call[:principal] do
          {:session, _session_key} ->
            case DB.transaction(db, fn txn ->
                   SentinelSubscriptions.unsubscribe_in_txn(
                     txn,
                     call,
                     call.params[:subscription_id]
                   )
                 end) do
              {:ok, result} -> result
              {:error, error} -> raise error
            end

          _ ->
            %{code: "not_authorized", message: "an active session is required to unsubscribe"}
        end
      end,
      {"kungfu-setup", []} => fn call -> kungfu_setup_result(config, db, call.params[:name]) end,
      {"host-toolchain-set", []} =>
        admin_call_handler(db, fn call ->
          p = call.params

          case Placement.set_toolchain_dirs(db, p.host, p.dirs, call.origin) do
            {:ok, row} when p.dirs == [] ->
              Map.put(
                row,
                :effect,
                "this host's adapter PATH now keeps the inherited value unchanged"
              )

            {:ok, row} ->
              preview = Placement.toolchain_path_preview(config, p.host)

              Map.put(
                row,
                :effect,
                "this host's adapter PATH is now fully constructed: #{preview}"
              )

            {:error, denial} ->
              denial
          end
        end),
      {"register-host", ["host.registered"]} =>
        admin_call_handler(db, fn call ->
          p = call.params
          # The dumb half of assimilation (spec §Placement): the CLI ceremony
          # prepared the machine; this records the fact. The topology is the
          # operator's to declare.
          previous_entry = Placement.hosts(config.base_dir, db)[p.name]

          {:ok, registration} =
            Placement.register_host_with_firehose(
              db,
              p.name,
              %{
                ssh: p[:ssh] || p.name,
                base_dir: Map.fetch!(p, :base_dir),
                cli_bin: p[:cli_bin],
                adapter_bin_dir: p[:adapter_bin_dir]
              },
              call
            )

          entry = registration.entry

          :ok = start_credential_child(config, db, p.name, previous_entry, entry)

          # The operator who just assimilated this machine will run `onboard` ON
          # it, and that shell has no session token. Provisioning is the gateway's
          # because only the gateway knows its advertised url and the org token.
          case Placement.provision_endpoint(
                 config.base_dir,
                 p.name,
                 entry,
                 provision_opts(config)
               ) do
            :ok ->
              %{
                host: StateResources.host(registration.projection),
                changed: registration.changed
              }

            {:error, reason} ->
              %{code: to_string(reason), message: endpoint_failure_message(reason, p.name)}
          end
        end),
      {"update-clients", []} =>
        admin_handler(db, fn _params ->
          hosts =
            config.base_dir
            |> Placement.hosts(db)
            |> Enum.flat_map(fn
              {name, %{ssh: ssh} = host} when not is_nil(ssh) ->
                [%{name: name, ssh: ssh, cli_bin: host[:cli_bin], base_dir: host[:base_dir]}]

              {_name, %{ssh: nil}} ->
                []
            end)
            |> Enum.sort_by(& &1.name)

          # The ACP adapter pins this gateway launches with. The CLI brings every
          # satellite's adapters to exactly these, whatever they hold now.
          adapters =
            for module <- Harness.all(), Harness.npm_adapter?(module) do
              %{package: module.install_package(), version: module.adapter_version()}
            end

          %{hosts: hosts, adapters: adapters}
        end),
      {"identity-edit", ["identity.updated"]} =>
        identity_mutation_handler(config, db, fn call ->
          identity_edit_result(config, db, call)
        end),
      {"identity-status", []} =>
        admin_call_handler(db, fn call -> identity_status_result(config, db, call) end),
      {"identity-relearn", ["identity.updated", "kungfu.updated"]} =>
        identity_mutation_handler(config, db, fn call ->
          identity_relearn_result(config, db, call)
        end),
      {"identity-repoint", []} =>
        admin_call_handler(db, fn call -> identity_repoint_result(config, db, call) end),
      {"learn", ["identity.updated", "kungfu.updated"]} =>
        identity_mutation_handler(config, db, fn call ->
          identity_learn_result(config, db, call)
        end),
      {"unlearn", ["identity.updated", "kungfu.updated"]} =>
        identity_mutation_handler(config, db, fn call ->
          identity_unlearn_result(config, db, call)
        end),
      {"kungfu-list", []} => fn _call -> %{bundles: Identity.available_bundles()} end,
      {"identity-apply", []} =>
        admin_call_handler(db, fn call -> identity_apply_result(config, db, call) end),
      {"kungfu-scaffold", ["identity.updated", "kungfu.updated"]} =>
        identity_mutation_handler(config, db, fn call ->
          candidate =
            Archetypes.scaffold_kungfu!(
              config.base_dir,
              call.params.name,
              call.params.purpose,
              call.origin
            )

          publish_identity_candidate(config, db, call, candidate, %{
            kungfu: call.params.name,
            paths: candidate.paths
          })
        end),
      {"onboard", []} => admin_call_handler(db, fn call -> onboard_result(config, call) end),
      {"accounts", []} =>
        admin_call_handler(db, fn call -> accounts_result(config, db, call.params) end),
      {"promote-user", ["user.promoted", "user.demoted"]} =>
        admin_call_handler(db, fn call ->
          p = call.params

          result =
            Devices.promote_user_with_firehose(db, p.user_id, Map.get(p, :is_admin, true), call)

          %{user: StateResources.user(result.user), changed: result.changed}
        end),
      {"add-user", ["user.added"]} =>
        admin_call_handler(db, fn call ->
          p = call.params

          case Devices.add_user_with_firehose(db, p.user_id, Map.get(p, :is_admin, false), call) do
            %{code: "user_exists"} = refusal -> refusal
            user -> %{user: StateResources.user(user)}
          end
        end),
      {"user-accounts", []} => fn call ->
        UserAccounts.list(db, principal_caller(db, call)[:owner_user_id], call.params)
      end,
      {"user-account-add", []} => fn call ->
        UserAccounts.add(db, principal_caller(db, call)[:owner_user_id], call.params)
      end,
      {"user-account-remove", []} => fn call ->
        UserAccounts.remove(db, principal_caller(db, call)[:owner_user_id], call.params)
      end,
      {"read-marker-set", ["read_marker.updated"]} => fn call ->
        read_marker_result(db, call, :set)
      end,
      {"read-marker-clear", ["read_marker.updated"]} => fn call ->
        read_marker_result(db, call, :clear)
      end,
      {"subtree-guidance-set", []} => fn call ->
        subtree_guidance_result(db, call, :set)
      end,
      {"subtree-guidance-withdraw", []} => fn call ->
        subtree_guidance_result(db, call, :withdraw)
      end,
      {"subtree-guidance-show", []} => fn call ->
        subtree_guidance_result(db, call, :show)
      end,
      {"config", ["config.updated"]} =>
        admin_call_handler(db, fn call -> config_result(config, db, call) end),
      {"holder-prod-report", []} =>
        admin_handler(db, fn params ->
          Tightbeam.HolderProd.Report.read(
            db,
            params[:since],
            params[:until],
            System.system_time(:millisecond)
          )
        end),
      {"harness-process-settle", []} =>
        admin_call_handler(db, fn call ->
          case Tightbeam.HarnessProcess.settle(
                 db,
                 call.params.launch_id,
                 call.params.adapter_key,
                 call.origin
               ) do
            {:ok, result} -> result
            :already_resolved -> %{launch_id: call.params.launch_id, status: "already_settled"}
            {:error, reason} -> %{code: "launch_settlement_refused", message: inspect(reason)}
          end
        end),
      {"harness-processes", []} =>
        admin_handler(db, fn _params ->
          coordinator = Map.get(config, :adapter_coordinator, Tightbeam.AdapterCoordinator)
          %{harness_processes: AdapterCoordinator.harness_processes(coordinator)}
        end),
      {"role-create", ["role.created"]} => fn call -> role_create_result(db, call) end,
      {"role-bind", ["role.bound"]} => fn call -> role_bind_result(db, call) end,
      {"role-rm", ["role.removed"]} => fn call -> role_rm_result(db, call) end,
      {"role-list", []} => fn _call -> role_list_result(db) end,
      {"work-item-create", ["work_item.created", "wake.scheduled"]} => fn call ->
        WorkItems.__handle__(
          db,
          "work-item-create",
          call
          |> Map.put(:on_work_item_change, item_change)
          |> Map.put(:on_routing_wake_scheduled_in_txn, fn txn, wake ->
            Tightbeam.Firehose.Publisher.committed_in_txn(
              txn,
              "wake.scheduled",
              wake,
              %{"workItemId" => wake.work_item_id}
            )
          end)
        )
      end,
      {"work-item-handoff", ["work_item.created", "work_item.updated", "wake.scheduled"]} =>
        fn call ->
          WorkItems.__handle__(
            db,
            "work-item-handoff",
            call
            |> Map.put(:on_work_item_change, item_change)
            |> Map.put(:on_routing_wake_scheduled_in_txn, fn txn, wake ->
              Tightbeam.Firehose.Publisher.committed_in_txn(
                txn,
                "wake.scheduled",
                wake,
                %{"workItemId" => wake.work_item_id}
              )
            end)
            |> Map.put(:on_work_item_handoff_in_txn, fn txn, item, created? ->
              class = if created?, do: "work_item.created", else: "work_item.updated"
              row = StateResources.query_work_item(txn, item.id, call) || item

              Tightbeam.Firehose.Publisher.committed_in_txn(
                txn,
                class,
                Tightbeam.StateResources.work_item(row),
                %{"workItemId" => item.id},
                Map.get(call, :firehose_hub, Tightbeam.Firehose.Hub)
              )
            end)
          )
        end,
      {"breathing", []} => fn call -> Tightbeam.Breathing.handle(db, call) end,
      {"work-item-get", []} => fn call -> WorkItems.__handle__(db, "work-item-get", call) end,
      {"work-item-trace", []} => fn call -> WorkItems.__handle__(db, "work-item-trace", call) end,
      {"transcript", []} => fn call -> Tightbeam.Transcript.read(db, call) end,
      {"attend", []} => fn call -> attend_result(db, call) end,
      {"execution-map", []} => fn call -> Tightbeam.ExecutionMap.roster(db, call) end,
      {"execution-map-select", []} => fn call -> Tightbeam.ExecutionMap.topline(db, call) end,
      {"run-witness", []} => fn call ->
        Tightbeam.CommandExecutions.Witness.handle(
          db,
          "run-witness",
          call,
          witness_deps(db, config)
        )
      end,
      {"run-witness-receipt", []} => fn call ->
        Tightbeam.CommandExecutions.Witness.handle(
          db,
          "run-witness-receipt",
          call,
          witness_deps(db, config)
        )
      end,
      {"toplines", []} => fn call -> Tightbeam.Toplines.__handle__(db, "toplines", call) end,
      {"topline", []} => fn call -> Tightbeam.Toplines.__handle__(db, "topline", call) end,
      {"topline-create", []} => fn call ->
        Tightbeam.Toplines.__handle__(db, "topline-create", call)
      end,
      {"topline-update", []} => fn call ->
        Tightbeam.Toplines.__handle__(db, "topline-update", call)
      end,
      {"topline-close", []} => fn call ->
        Tightbeam.Toplines.__handle__(db, "topline-close", call)
      end,
      {"topline-reopen", []} => fn call ->
        Tightbeam.Toplines.__handle__(db, "topline-reopen", call)
      end,
      {"topline-link-work", []} => fn call ->
        Tightbeam.Toplines.__handle__(db, "topline-link-work", call)
      end,
      {"topline-unlink-work", []} => fn call ->
        Tightbeam.Toplines.__handle__(db, "topline-unlink-work", call)
      end,
      {"topline-concern-create", []} => fn call ->
        Tightbeam.Toplines.__handle__(db, "topline-concern-create", call)
      end,
      {"topline-concern-link-work", []} => fn call ->
        Tightbeam.Toplines.__handle__(db, "topline-concern-link-work", call)
      end,
      {"topline-concern-unlink-work", []} => fn call ->
        Tightbeam.Toplines.__handle__(db, "topline-concern-unlink-work", call)
      end,
      {"topline-work-leave-unlinked", []} => fn call ->
        Tightbeam.Toplines.__handle__(db, "topline-work-leave-unlinked", call)
      end,
      {"topline-placement-list", []} => fn call ->
        Tightbeam.Toplines.__handle__(db, "topline-placement-list", call)
      end,
      {"work-item-wait", ["work_item.updated", "wake.scheduled"]} => fn call ->
        WorkItems.__handle__(db, "work-item-wait", call)
      end,
      {"work-item-wait-withdraw", ["work_item.updated"]} => fn call ->
        WorkItems.__handle__(db, "work-item-wait-withdraw", call)
      end,
      {"work-item-list", []} => fn call -> WorkItems.__handle__(db, "work-item-list", call) end,
      {"work-item-update", ["work_item.updated"]} => fn call ->
        WorkItems.__handle__(
          db,
          "work-item-update",
          call
          |> Map.put(:on_work_item_change, item_change)
        )
      end,
      {"work-item-icebox", ["work_item.iceboxed"]} =>
        work_item_disposition(db, "work-item-icebox", item_change),
      {"work-item-reopen", ["work_item.reopened"]} =>
        work_item_disposition(db, "work-item-reopen", item_change),
      {"work-item-close", ["work_item.closed"]} =>
        work_item_disposition(db, "work-item-close", item_change),
      {"work-item-fail", ["work_item.failed"]} =>
        work_item_disposition(db, "work-item-fail", item_change),
      {"assign", ["assignment.opened"]} => fn call ->
        call =
          call
          |> Map.put(:on_assignment_change, assignment_change)
          |> Map.put(:on_work_item_change, item_change)

        Assignments.__handle__(db, "assign", call)
      end,
      {"dispatch",
       [
         "assignment.opened",
         "work_item.updated",
         "message.created",
         "wake.scheduled",
         "wake.canceled",
         "session.updated"
       ]} => fn call ->
        call =
          call
          |> Map.put(:on_assignment_change, assignment_change)
          |> Map.put(:on_work_item_change, item_change)
          |> Map.put(:on_dispatch_delivery, fn delivery, _ ->
            complete_delivery(db, delivery)
          end)

        Assignments.__handle__(db, "dispatch", call)
      end,
      {"attest", ["attest.filed", "assignment.closed", "wake.canceled"]} => fn call ->
        Assignments.__handle__(
          db,
          "attest",
          call
          |> Map.put(:on_assignment_change, assignment_change)
          |> Map.put(
            :artifact_evidence_config,
            Map.take(config, [
              :artifact_blob_root,
              :artifact_blob_secondary_roots,
              :artifact_archive_inline_limit_bytes
            ])
          )
          |> Map.put(:wake_scheduler, Map.get(config, :wake_scheduler, Tightbeam.WakeScheduler))
        )
      end,
      {"check-attest", []} => fn call -> AttestFileCheck.check(db, config, call) end,
      {"attests", []} => fn call -> Assignments.__handle__(db, "attests", call) end,
      {"assignment-get", []} => fn call -> Assignments.__handle__(db, "assignment-get", call) end,
      {"assignment-commitref-correct", []} => fn call ->
        Tightbeam.AssignmentCommitRefCorrections.__handle__(
          db,
          "assignment-commitref-correct",
          Map.put(call, :firehose_work_item_summary, true)
        )
      end,
      {"revoke-assignment", ["assignment.closed"]} => fn call ->
        Assignments.__handle__(
          db,
          "revoke-assignment",
          Map.put(call, :on_assignment_change, assignment_change)
        )
      end,
      {"reopen-assignment", ["assignment.reopened"]} => fn call ->
        Assignments.__handle__(
          db,
          "reopen-assignment",
          call
          |> Map.put(:on_assignment_change, assignment_change)
        )
      end,
      {"repair-assignment", ["message.created", "session.updated"]} => fn call ->
        repair_assignment_result(config, db, call)
      end,
      {"harness-health-observe-other", []} => fn call ->
        params =
          call.params
          |> Map.put_new(:source_session_key, call.session_key)
          |> Map.put(:principal, call.principal)

        case HarnessHealth.observe_other(db, params) do
          {:error, error} -> error
          {status, detail} -> %{ok: true, status: status, incident: detail}
        end
      end,
      {"harness-health-resolve-other", []} => fn call ->
        params = call.params |> Map.put(:principal, call.principal)

        case HarnessHealth.resolve_other(db, params) do
          {:error, error} -> error
          {status, detail} -> %{ok: true, status: status, incident: detail}
          :already_healthy -> %{ok: true, status: :already_healthy}
        end
      end,
      {"harness-health-review-other", []} => fn call ->
        params = call.params |> Map.put(:principal, call.principal)

        case HarnessHealth.review_other(db, params) do
          {:error, error} -> error
          {:ok, detail} -> %{ok: true, review: detail}
        end
      end,
      {"harness-health-close-promotion", []} => fn call ->
        params = call.params |> Map.put(:principal, call.principal)

        case HarnessHealth.close_other_promotion(db, params) do
          {:error, error} -> error
          {:ok, detail} -> %{ok: true, promotion: detail}
        end
      end,
      {"harness-health-evidence-other", []} => fn call ->
        case HarnessHealth.read_other_evidence(db, call.params.incident_id, call.principal) do
          {:error, error} -> error
          {:ok, detail} -> %{ok: true, evidence: detail}
        end
      end,
      {"harness-health-retry", []} =>
        admin_call_handler(db, fn call ->
          case Tightbeam.HarnessHealth.RecoverySchedule.retry_now(db, call.params.incident_id) do
            {:ok, cycle_id} -> %{status: "probe_scheduled", cycle_id: cycle_id}
            {:already_running, cycle_id} -> %{status: "probe_running", cycle_id: cycle_id}
            {:error, message} -> %{code: "recovery_retry_refused", message: message}
          end
        end),
      {"assignments", []} => fn call -> Assignments.__handle__(db, "assignments", call) end,
      {"inspect", []} => fn call -> inspect_result(config, db, call) end,
      {"cancel", ["turn.ended", "session.updated"]} => fn call ->
        if Map.has_key?(call.params, :assignment_id) or Map.has_key?(call.params, :reason) do
          assignment_stop_turn_result(config, db, call)
        else
          cancel_result(db, call)
        end
      end,
      {"steer", ["message.created"]} => fn call ->
        steer_result(config, db, call)
      end,
      {"resume-claim", []} => fn call -> resume_claim_result(db, call) end,
      {"settle-turn", ["turn.ended", "session.updated"]} => fn call ->
        settle_turn_result(db, call)
      end,
      {"clear-stranded", ["turn.ended", "session.updated"]} => fn call ->
        clear_stranded_result(config, db, call)
      end,
      {"critical", ["critical_lease.updated"]} => fn call -> critical_result(config, db, call) end,
      {"spawn", ["session.spawned"]} => fn call -> spawn_result(config, db, call) end,
      {"tune", ["transition.recorded", "session.updated", "session.harness_changed"]} =>
        fn call ->
          tune_result(config, db, call)
        end,
      {"session-reparent", []} => fn call -> Tightbeam.SessionReparent.handle(db, call) end,
      {"session-custody-transfer", ["wake.scheduled", "work_item.updated"]} => fn call ->
        Tightbeam.SessionCustodyTransfer.handle(
          db,
          call
          |> Map.put(:firehose_work_item_summary, true)
          |> Map.put(
            :transfer_assignment_custody_in_txn,
            &Assignments.transfer_current_custody_in_txn/5
          ),
          &WorkItems.transfer_delivery_owner_in_txn/5
        )
      end,
      {"assignment-opener-accept", ["wake.scheduled"]} => fn call ->
        Tightbeam.AssignmentOpenerAcceptance.handle(db, call)
      end,
      {"session-po-set", ["wake.scheduled"]} => fn call ->
        SessionPoAssociations.handle(db, call)
      end,
      {"retire-withdraw", ["wake.canceled"]} => fn call -> retire_withdraw_result(db, call) end,
      {"retire", ["session.retired", "wake.scheduled"]} => fn call ->
        retire_result(config, db, call)
      end
    }
    |> compile_handler_specs!()
  end

  # Classes the runtime emits itself, outside any verb's declared effects,
  # derived from the state resource declaration (priv/state_resources.json).
  @direct_state_classes Tightbeam.StateResourceContract.direct_state_classes()

  @doc false
  @spec compile_handler_specs!(map()) ::
          %{String.t() => %{handler: (map() -> term()), effects: [String.t()]}}
  def compile_handler_specs!(raw_specs) when is_map(raw_specs) do
    specs =
      Enum.map(raw_specs, fn
        {{verb, effects}, handler}
        when is_binary(verb) and is_list(effects) and is_function(handler, 1) ->
          if Enum.all?(effects, &is_binary/1) and Enum.uniq(effects) == effects do
            {verb, %{handler: handler, effects: effects}}
          else
            raise ArgumentError,
                  "invalid gateway handler spec for #{inspect(verb)}: effects must be unique class names"
          end

        {key, _handler} ->
          raise ArgumentError,
                "invalid gateway handler spec entry #{inspect(key)}: " <>
                  "every executable handler must bind its accepted-result effects"
      end)

    duplicates =
      specs
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.filter(fn {_verb, entries} -> length(entries) > 1 end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    if duplicates != [] do
      raise ArgumentError, "duplicate gateway handler specs: #{inspect(duplicates)}"
    end

    Map.new(specs)
  end

  defp canonical_post_attachments(nil), do: {:ok, []}

  defp validate_post_attachments(_db, _config, _call, []), do: :ok

  defp validate_post_attachments(db, config, call, attachments) do
    user_id =
      case Map.get(call, :principal) do
        {:user, id} when is_binary(id) ->
          id

        _ ->
          case Map.get(call, :origin) do
            "user:" <> id when id != "" -> id
            _ -> nil
          end
      end

    if is_binary(user_id) do
      AttachmentDelivery.validate_post(db, config.base_dir, user_id, attachments)
    else
      {:error, :invalid_asset}
    end
  end

  defp canonical_post_attachments(attachments) when is_list(attachments) do
    if Enum.all?(attachments, &canonical_attachment?/1), do: {:ok, attachments}, else: :error
  end

  defp canonical_post_attachments(_attachments), do: :error

  defp human_post_receipt(db, session_key, device_id, client_message_id) do
    case DB.query(
           db,
           """
           SELECT m.id,
             (SELECT t.seq FROM turns t
              WHERE t.sessionKey=m.sessionKey AND t.messageId=m.id
              ORDER BY t.seq LIMIT 1)
           FROM messages m
           WHERE m.sessionKey=?1 AND m.deviceId=?2 AND m.clientMessageId=?3
           ORDER BY m.seq DESC LIMIT 1
           """,
           [session_key, device_id, client_message_id]
         ) do
      {:ok, [[message_id, turn_seq]]} ->
        turn_seq =
          turn_seq ||
            human_post_delivery_turn_seq(db, session_key, device_id, client_message_id)

        %{message_id: message_id, turn_seq: turn_seq}

      {:ok, []} ->
        raise DB.Error,
          message: "persisted human post is missing its canonical message receipt"

      {:error, error} ->
        raise error
    end
  end

  defp canonical_attachment?(attachment) when is_map(attachment) do
    Enum.sort(Map.keys(attachment)) == ~w(assetId filename mimeType size) and
      is_binary(attachment["assetId"]) and is_binary(attachment["mimeType"]) and
      is_binary(attachment["filename"]) and is_integer(attachment["size"])
  end

  defp canonical_attachment?(_attachment), do: false

  # `run --witness` keeps its record below these layers; the gateway supplies
  # the session lookup, the session's placement and assignment visibility.
  defp witness_deps(db, config) do
    %{
      session: &Org.get(db, &1),
      placement: &witness_placement(db, config, &1),
      assignment_visible?: fn txn, assignment_id, call ->
        not is_nil(StateResources.query_assignment(txn, assignment_id, call))
      end,
      launcher:
        Map.get(config, :witness_launcher, fn db, launch ->
          # A work item's plan may read this receipt; it is re-read in the
          # transaction that settles the receipt.
          Tightbeam.CommandExecutions.WitnessLaunch.start(db, launch,
            on_change: &Tightbeam.WorkItemSummary.source_changed_in_txn/2
          )
        end)
    }
  end

  # The run uses the session's registered placement and its authority. What
  # cannot be reproduced is refused before anything is launched.
  defp witness_placement(db, config, session) do
    {_harness, identity, host} = adapter_key(session)
    hosts = Placement.hosts(config.base_dir, db)
    refuse = &%{code: "placement_unsupported", message: &1 <> "; nothing was launched"}

    cond do
      Tightbeam.Sandbox.parse_identity(identity) ->
        {:error, refuse.("run --witness cannot yet reproduce this session's sandbox containment")}

      session.harness == "cursor" ->
        {:error, refuse.("run --witness cannot yet run as this session's dedicated account")}

      not Map.has_key?(hosts, host) ->
        {:error, refuse.("session host #{host} is not registered")}

      hosts[host].ssh != nil ->
        witness_satellite(hosts[host], host, config, refuse)

      is_nil(Map.get(config, :cli_bin)) ->
        {:error, refuse.("the gateway has no installed supervisor to launch")}

      true ->
        {:ok,
         %{
           "kind" => "local",
           "host" => host,
           "channel" => "gateway-launch",
           "command" => [Path.join(config.cli_bin, "tightbeam"), "command-exec", "--witness"],
           # The gateway launches this one itself, so the supervisor checks
           # the manifest's pin against the gateway's own name for the host.
           "env" => %{"TIGHTBEAM_LOCAL_HOST_NAME" => host}
         }}
    end
  end

  # A satellite runs its own installed supervisor over the host's SSH
  # destination, the same channel harness launches use. The remote shell
  # receives the host pin in the command line, as remote harness env is.
  defp witness_satellite(row, host, config, refuse) do
    ssh = Map.get_lazy(config, :witness_ssh, fn -> System.find_executable("ssh") end)

    cond do
      is_nil(row.cli_bin) ->
        {:error, refuse.("satellite host #{host} has no installed CLI registered")}

      is_nil(ssh) ->
        {:error, refuse.("ssh is not available to reach satellite host #{host}")}

      true ->
        shell = &("'" <> String.replace(&1, "'", "'\\''") <> "'")

        {:ok,
         %{
           "kind" => "satellite",
           "host" => host,
           "channel" => "gateway-ssh",
           "command" =>
             [ssh, "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", row.ssh, "exec", "env"] ++
               [
                 shell.("TIGHTBEAM_LOCAL_HOST_NAME=" <> host),
                 shell.(Path.join(row.cli_bin, "tightbeam")),
                 "command-exec",
                 "--witness"
               ],
           "env" => %{}
         }}
    end
  end

  @doc "The immutable verb-handler table (see moduledoc list) — built once, passed to Dispatch."
  @spec handlers(config()) :: Tightbeam.Dispatch.handlers()
  def handlers(config) do
    Map.new(handler_specs(config), fn {verb, spec} -> {verb, spec.handler} end)
  end

  @doc "Accepted-result state effects from the same entries as the immutable handler table."
  @spec handler_effects(config()) :: %{String.t() => [String.t()]}
  def handler_effects(config) do
    Map.new(handler_specs(config), fn {verb, spec} -> {verb, spec.effects} end)
  end

  @spec emitted_state_classes(%{String.t() => [String.t()]}) :: [String.t()]
  def emitted_state_classes(handler_effects) do
    handler_effects
    |> Map.values()
    |> List.flatten()
    |> Kernel.++(@direct_state_classes)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # A terminal-disposition handler routes the owner doorbell through the same
  # work_item_events seam as create/update.
  defp work_item_disposition(db, verb, item_change) do
    fn call ->
      WorkItems.__handle__(db, verb, Map.put(call, :on_work_item_change, item_change))
    end
  end

  defp repair_assignment_result(config, db, call) do
    p = call.params
    assignment_id = p[:assignment_id]

    with {:ok, assignment} <- repair_assignment(db, assignment_id),
         :ok <- repair_authorized(db, call, assignment),
         {:ok, repair_key, fingerprint} <- repair_request(p),
         principal = repair_principal(call.principal),
         {:ok, claim} <-
           Ledger.begin_assignment_repair(
             db,
             assignment.id,
             repair_key,
             fingerprint,
             p[:action],
             principal
           ) do
      case claim do
        {:replay, result} ->
          result

        {:in_progress, attempt_id} ->
          %{
            ok: false,
            code: "repair_in_progress",
            message:
              "repair attempt #{attempt_id} is already claimed; its outcome must be reconciled before another effect"
          }

        {:claimed, attempt_id} ->
          execute_claimed_assignment_repair(
            config,
            db,
            call,
            assignment,
            attempt_id
          )
      end
    else
      {:error, :repair_key_conflict} ->
        %{
          ok: false,
          code: "repair_key_conflict",
          message: "repair key is already bound to a different request for this assignment"
        }

      {:error, error} ->
        ErrorDiagnostic.put(
          %{ok: false, code: "repair_state_failed", message: inspect(error)},
          ErrorDiagnostic.for_reason(error, operation: "assignment_repair", phase: "claim")
        )

      {:error, code, message} ->
        %{ok: false, code: code, message: message}
    end
  end

  defp repair_request(p) do
    repair_key = p[:idempotency_key]
    action = p[:action]

    cond do
      not is_binary(repair_key) or repair_key == "" ->
        {:error, "idempotency_key_required", "repair requires --key"}

      action not in ["tune", "restart", "rerun", "resume", "relaunch"] ->
        {:error, "invalid_request", "repair requires a sanctioned --action"}

      true ->
        fingerprint =
          JSON.encode!([
            action,
            p[:model],
            p[:effort],
            p[:context],
            p[:outcome],
            p[:turn_seq]
          ])

        {:ok, repair_key, fingerprint}
    end
  end

  defp execute_claimed_assignment_repair(config, db, call, assignment, attempt_id) do
    {result, incident} =
      with {:ok, session} <- repair_holder(db, assignment),
           :ok <- refuse_held(config, db, assignment),
           {:ok, incident} <- repair_incident(db, assignment, session, call.params[:action]) do
        {execute_assignment_repair(config, db, call, assignment, session, incident)
         |> with_repair_fyi(incident), incident}
      else
        {:error, code, message} -> {%{ok: false, code: code, message: message}, nil}
      end

    # The persisted outcome keeps its diagnostic so an exact replay returns the
    # original result; the published lifecycle row keeps its existing shape.
    recorded = Map.delete(result, :diagnostic)

    case Ledger.finish_assignment_repair(db, attempt_id, result) do
      :ok ->
        if incident, do: record_repair_result(db, call, assignment, incident, recorded)
        result

      {:error, reason} ->
        # The effect already ran; its own outcome rides beside the persistence
        # failure that replaced it.
        ErrorDiagnostic.put(
          %{
            ok: false,
            code: "repair_state_failed",
            message:
              "repair effect outcome could not be persisted; attempt #{attempt_id} remains claimed: #{inspect(reason)}"
          },
          ErrorDiagnostic.new("term",
            reason: reason,
            operation: "assignment_repair",
            phase: "persist_outcome",
            attempt_id: attempt_id,
            effect_result: recorded,
            cause: Map.get(result, :diagnostic)
          )
        )
    end
  end

  defp repair_assignment(db, assignment_id) when is_binary(assignment_id) do
    case DB.query(
           db,
           """
           SELECT id,subject,holderKey,openedByUser,
                  COALESCE(currentOpenerSessionKey,openedBySession),workItemId,state
           FROM assignments WHERE id=?1
           """,
           [assignment_id]
         ) do
      {:ok, [[id, subject, holder, by_user, by_session, work_item, "open"]]} ->
        {:ok,
         %{
           id: id,
           subject: subject,
           holder: holder,
           opened_by_user: by_user,
           opened_by_session: by_session,
           work_item_id: work_item
         }}

      _ ->
        {:error, "unknown_assignment", "unknown open assignment: #{assignment_id}"}
    end
  end

  defp repair_assignment(_db, _assignment_id),
    do: {:error, "invalid_request", "repair-assignment requires assignmentId"}

  # Any user, session or automation may repair; the attempt records who asked.
  defp repair_authorized(_db, %{principal: {kind, _}}, _assignment)
       when kind in [:user, :session, :process],
       do: :ok

  defp repair_authorized(_db, _call, _assignment),
    do: {:error, "principal_required", "assignment repair requires a user, session or process"}

  defp repair_holder(db, assignment) do
    case Org.get(db, assignment.holder) do
      %{state: "active"} = session -> {:ok, session}
      _ -> {:error, "holder_unavailable", "assignment holder is not an active session"}
    end
  end

  # An assignment whose only turn is queued behind a standing park fence has
  # nothing to repair: the turn starts when the fence lifts. Every action gets
  # the same answer, whether or not the incident links the assignment.
  defp refuse_held(config, db, assignment) do
    accounts_enabled = Map.get(config, :provider_accounts_enabled, false)

    case HarnessHealth.Hold.for_assignment(db, assignment.id, accounts_enabled) do
      nil ->
        :ok

      hold ->
        opener =
          if hold.opened_by_assignment_id,
            do:
              " The assignment whose failure opened the incident is #{hold.opened_by_assignment_id}.",
            else: ""

        {:error, "held_behind_incident",
         "this assignment's turn is held, not stuck; nothing here to repair. " <>
           hold.release <> opener}
    end
  end

  defp repair_incident(db, assignment, session, "resume") do
    case Ledger.claim_hold(db, session.session_key) do
      nil ->
        repair_harness_incident(db, assignment, session, "resume")

      %{assignmentId: assignment_id, seq: seq, readable: true}
      when assignment_id == assignment.id ->
        {:ok, %{id: nil, failure_class: "claim-refused", action: "resume", seq: seq}}

      _ ->
        {:error, "claim_resume_mismatch",
         "held head belongs to another assignment or its diagnostic is unreadable"}
    end
  end

  defp repair_incident(db, assignment, session, action),
    do: repair_harness_incident(db, assignment, session, action)

  defp repair_harness_incident(db, assignment, session, action) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT i.id,i.failureClass
        FROM harness_health_incidents i
        JOIN harness_health_assignments a ON a.incidentId=i.id
        WHERE a.assignmentId=?1 AND i.harness=?2 AND i.host=?3 AND i.state='open'
        ORDER BY i.openedAt DESC,i.id DESC
        """,
        [assignment.id, session.harness, session.host]
      )

    case rows do
      [[id, failure_class] | _] ->
        guidance = HarnessHealth.get(db, id).repair

        # A repair other than the incident's recommended one runs as
        # requested; the difference is stated as an FYI with its result.
        if action == guidance.action do
          {:ok, %{id: id, failure_class: failure_class, action: action}}
        else
          {:ok,
           %{
             id: id,
             failure_class: failure_class,
             action: action,
             fyi: [
               Tightbeam.RecordFyis.line(
                 "incident #{id} recommends #{guidance.action}; this repair requests #{action}"
               )
             ]
           }}
        end

      [] when action == "relaunch" ->
        {:ok, %{id: nil, failure_class: "never-launched", action: action}}

      [] ->
        {:error, "no_open_incident",
         "no open harness incident covers this assignment; use relaunch only for a holder with no turn"}
    end
  end

  defp execute_assignment_repair(_config, _db, _call, assignment, session, %{
         action: "resume",
         failure_class: "claim-refused",
         seq: seq
       }) do
    case Tightbeam.SessionLane.retry_claim(session.session_key, assignment.id, seq) do
      {:ok, ^seq} ->
        %{ok: true, action: "resume", assignmentId: assignment.id, turnSeq: seq}

      :no_lane ->
        %{ok: false, code: "no_lane", message: "no session lane is available"}

      {:error, failure} ->
        %{ok: false, code: "claim_refused", message: failure.reason}
    end
  end

  defp execute_assignment_repair(
         config,
         db,
         call,
         assignment,
         session,
         %{action: "tune"} = incident
       ) do
    model = call.params[:model]

    cond do
      not (is_binary(model) and model != "") ->
        %{ok: false, code: "model_required", message: "model_unavailable repair requires --model"}

      not failed_turn_available?(db, call, assignment) ->
        no_failed_turn()

      true ->
        tuned =
          tune_result(
            config,
            db,
            call
            |> Map.put(:session_key, session.session_key)
            |> Map.put(
              :params,
              %{setting: "set_model", model: model}
              |> maybe_put(:effort, call.params[:effort])
              |> maybe_put(:context, call.params[:context])
            )
            |> Map.put(:repair_assignment_id, assignment.id)
          )

        if Map.has_key?(tuned, :code),
          do: tuned,
          else: rerun_latest(db, call, assignment, incident)
    end
  end

  defp execute_assignment_repair(
         config,
         db,
         call,
         assignment,
         session,
         %{action: action} = incident
       )
       when action in ["restart", "resume"] do
    coordinator = Map.get(config, :adapter_coordinator, AdapterCoordinator)
    key = route_adapter_key(session, repair_route(config, db, session))

    # Refuse before closing the adapter or lifting the fence: both reach every
    # session on this harness and host, not only this assignment.
    if failed_turn_available?(db, call, assignment) do
      case AdapterCoordinator.close_adapter(coordinator, key) do
        :ok ->
          if incident.failure_class == "rate-limit-dead" do
            # The fence is the route's, whichever account's engine restarted.
            :ok = HarnessProcess.complete_park(db, fence_key(adapter_key(session)))
          end

          rerun_latest(db, call, assignment, incident)

        {:error, reason} ->
          repair_failed(reason, operation: "close_adapter", phase: "repair_#{action}")
      end
    else
      no_failed_turn()
    end
  end

  defp execute_assignment_repair(
         _config,
         db,
         call,
         assignment,
         _session,
         %{action: "rerun"} = incident
       ) do
    if call.params[:outcome] == "not-completed" do
      rerun_latest(db, call, assignment, incident)
    else
      %{
        ok: false,
        code: "outcome_reconciliation_required",
        message: "rerun requires --outcome not-completed; unknown outcomes are never replayed"
      }
    end
  end

  defp execute_assignment_repair(_config, db, call, assignment, _session, %{action: "relaunch"}) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT count(*) FROM turns WHERE assignmentId=?1", [assignment.id])

    if count == 0 do
      case deliver_prompt(assignment.holder, call.origin, assignment.subject,
             db: db,
             assignment_id: assignment.id,
             job_ref: assignment.work_item_id,
             sender: "assignment repair",
             wake_id: "repair-relaunch:#{assignment.id}",
             lane_manager: Map.get(call, :lane_manager, Tightbeam.LaneManager)
           ) do
        result when result in [:appended, :queued, :duplicate] ->
          %{ok: true, action: "relaunch", assignmentId: assignment.id}

        result ->
          repair_failed(result, operation: "deliver_prompt", phase: "repair_relaunch")
      end
    else
      %{
        ok: false,
        code: "holder_launched",
        message: "relaunch is only sanctioned when this assignment has produced no turn"
      }
    end
  end

  # The engine to restart: the one holding the conversation or, before there is
  # one, the one that failed to start it.
  defp repair_route(config, db, session) do
    if Org.current_pointer(db, session.session_key),
      do: resident_route(db, session),
      else: turn_route(config, db, session)
  end

  # The terminal turn a repair would rerun: the explicit one, or the latest.
  # Read before any repair effect so a refusal changes nothing.
  defp failed_turn_available?(db, call, assignment) do
    seq = call.params[:turn_seq]

    {sql, args} =
      if is_integer(seq) do
        {"SELECT 1 FROM turns WHERE seq=?2 AND assignmentId=?1 AND status IN ('failed','failed_unknown')",
         [assignment.id, seq]}
      else
        {"SELECT 1 FROM turns WHERE assignmentId=?1 AND status IN ('failed','failed_unknown') LIMIT 1",
         [assignment.id]}
      end

    match?({:ok, [[1]]}, DB.query(db, sql, args))
  end

  defp no_failed_turn,
    do: %{ok: false, code: "no_failed_turn", message: "assignment has no terminal failed turn"}

  defp rerun_latest(db, call, assignment, incident) do
    source_seq = call.params[:turn_seq]

    source_seq =
      if is_integer(source_seq) do
        source_seq
      else
        case DB.query(
               db,
               """
               SELECT seq FROM turns
               WHERE assignmentId=?1 AND status IN ('failed','failed_unknown')
               ORDER BY seq DESC LIMIT 1
               """,
               [assignment.id]
             ) do
          {:ok, [[seq]]} -> seq
          _ -> nil
        end
      end

    repair_key = call.params[:idempotency_key]

    cond do
      not is_integer(source_seq) ->
        no_failed_turn()

      not is_binary(repair_key) or repair_key == "" ->
        %{ok: false, code: "idempotency_key_required", message: "repair requires --key"}

      true ->
        principal = repair_principal(call.principal)

        case Ledger.repair_terminal(db, source_seq, assignment.id, repair_key, principal) do
          {:ok, {status, attempt_seq, attempt_id}} ->
            LaneManager.ensure_lane(
              Map.get(call, :lane_manager, Tightbeam.LaneManager),
              assignment.holder
            )

            %{
              ok: true,
              action: incident.action,
              incidentId: incident.id,
              assignmentId: assignment.id,
              sourceTurnSeq: source_seq,
              attemptTurnSeq: attempt_seq,
              attemptId: attempt_id,
              dedupe: to_string(status)
            }

          {:error, reason} ->
            repair_failed(reason, operation: "repair_terminal", phase: "repair_rerun")
        end
    end
  end

  defp with_repair_fyi(%{code: _} = result, _incident), do: result
  defp with_repair_fyi(result, %{fyi: fyi}), do: Map.put(result, :fyi, fyi)
  defp with_repair_fyi(result, _incident), do: result

  # The public message stays the inspected classification; the reason's own
  # structure and any carried node ride in the diagnostic.
  defp repair_failed(reason, facts) do
    ErrorDiagnostic.put(
      %{ok: false, code: "repair_failed", message: inspect(ErrorDiagnostic.classified(reason))},
      ErrorDiagnostic.with_facts(reason, facts)
    )
  end

  defp record_repair_result(db, call, assignment, incident, result) do
    detail =
      JSON.encode!(%{
        assignmentId: assignment.id,
        incidentId: incident.id,
        action: incident.action,
        principal: repair_principal(call.principal),
        result: result
      })

    kind =
      if result[:ok] == true,
        do: "harness_health_repair_started",
        else: "harness_health_repair_failed"

    EventLog.lifecycle(db, kind, assignment.id, detail)
    :ok
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp repair_principal({kind, id})
       when kind in [:user, :session, :process] and is_binary(id),
       do: "#{kind}:#{id}"

  defp repair_principal(value) when is_binary(value) and value != "", do: value
  defp repair_principal(_value), do: "process:tightbeam"

  @doc """
  Shared turn-bearing delivery (gateway.ts `deliverPrompt`): ONE transaction
  appends the echo (Projection) + enqueues the turn (Ledger.enqueue_in_txn),
  then broadcasts the echo and nudges the lane. Returns the dedupe outcome.
  """
  @spec deliver_prompt(String.t(), String.t(), String.t(), keyword()) ::
          :appended
          | :queued
          | :duplicate
          | :conflict
          | :skipped
  def deliver_prompt(session_key, origin, prompt, opts \\ []) do
    db = Keyword.get(opts, :db, Tightbeam.DB)

    result =
      DB.transaction_then(
        db,
        fn txn -> deliver_prompt_in_txn(txn, session_key, origin, prompt, opts) end,
        fn txn, delivery ->
          Tightbeam.Wakes.row_commit_in_txn(txn, [])
          delivery
        end,
        data_kind: "row-commit-effects"
      )

    case result do
      {:ok, {:staged, _wake}} ->
        :queued

      {:ok, delivery} ->
        complete_delivery(db, delivery)

      {:error, %{retryable: true} = error} ->
        raise error

      {:error, %{message: message}} when is_binary(message) ->
        if String.contains?(message, "UNIQUE"),
          do: :duplicate,
          else: raise(DB.Error, message: message)

      {:error, error} ->
        raise error
    end
  end

  # A batched human post is delivered by a carrier turn whose messageId is not
  # the post's own message; the source wake records that turn instead.
  defp human_post_delivery_turn_seq(db, session_key, device_id, client_message_id) do
    case DB.query(
           db,
           """
           SELECT deliveredTurnSeq FROM wakes
           WHERE sessionKey=?1 AND consumer='prompt' AND digest=0
             AND sourceClientIdentity IS NOT NULL
             AND json_extract(sourceClientIdentity,'$.targetSessionKey')=?1
             AND json_extract(sourceClientIdentity,'$.deviceId')=?2
             AND json_extract(sourceClientIdentity,'$.clientMessageId')=?3
           LIMIT 1
           """,
           [session_key, device_id, client_message_id]
         ) do
      {:ok, [[turn_seq]]} -> turn_seq
      {:ok, []} -> nil
      {:error, error} -> raise error
    end
  end

  @doc "Delivery's DB-only core for callers already inside the DB owner transaction."
  defdelegate deliver_prompt_in_txn(txn, session_key, origin, prompt, opts \\ []),
    to: Tightbeam.Delivery

  @doc false
  defdelegate deliver_waiting_human_post_in_txn(
                txn,
                session_key,
                origin,
                prompt,
                identity,
                opts \\ []
              ),
              to: Tightbeam.Delivery

  @doc false
  defdelegate decorate_delivery_prompt(prompt, sender), to: Tightbeam.Delivery

  @doc false
  defdelegate decorate_human_prompt(prompt, submitter), to: Tightbeam.Delivery

  defp post_submitter(db, %{origin: "user:" <> user_id, session_key: key}, nil) do
    case Org.get(db, key) do
      %{owner_user_id: owner} when owner != user_id ->
        %{"identity" => user_id, "displayName" => user_id}

      _ ->
        nil
    end
  end

  defp post_submitter(_db, _call, submitter), do: submitter

  defp canonical_submitter(nil), do: {:ok, nil}

  defp canonical_submitter(%{"identity" => identity, "displayName" => name} = value)
       when (is_nil(identity) or is_binary(identity)) and (is_nil(name) or is_binary(name)) and
              map_size(value) == 2 do
    if is_nil(identity) and is_nil(name), do: {:ok, nil}, else: {:ok, value}
  end

  defp canonical_submitter(_), do: {:error, :submitter}

  @doc "Publish and lane-nudge a delivery after its transaction commits."
  @spec complete_delivery(DB.server(), term()) ::
          :appended
          | :queued
          | :duplicate
          | :conflict
          | :skipped
  def complete_delivery(db, {:appended, actual_session_key, message, opts}) do
    # The delivery transaction has already committed its immutable turn and
    # deliveredTurnSeq. Wake the existing source-owning scheduler to reconcile
    # after delivery without making source reads part of this recipient's path.
    if is_binary(opts[:wake_id]) do
      Wakes.delivery_outcome_committed(db, actual_session_key, opts[:wake_id])
    end

    if nudge_lane(Keyword.get(opts, :lane_manager, Tightbeam.LaneManager), actual_session_key) ==
         :lane_down do
      DB.transaction(db, fn txn ->
        if DB.Txn.q(
             txn,
             "SELECT 1 FROM turns WHERE sessionKey=?1 AND messageId=?2 AND status='queued'",
             [actual_session_key, message.id]
           ) != [] do
          source_ids =
            case opts[:wake_id] do
              wake_id when is_binary(wake_id) ->
                case NoticeBatcher.carrier_source_ids_in_txn(txn, wake_id) do
                  [] -> [wake_id]
                  ids -> ids
                end

              _ ->
                []
            end

          Tightbeam.Delivery.bounce_unresponsive_in_txn(
            txn,
            actual_session_key,
            source_ids,
            message.sender,
            message.id,
            "the recipient's lane is down"
          )
        end
      end)
    end

    :appended
  end

  def complete_delivery(_db, {:staged, _wake}) do
    :queued
  end

  def complete_delivery(_db, :skipped), do: :skipped
  def complete_delivery(_db, {:duplicate, _message}), do: :duplicate
  def complete_delivery(_db, {:conflict, _message}), do: :conflict

  # The turn is already committed. A starting manager handles the cast after
  # initialization, and a missing one picks up queued turns on reconciliation.
  defp nudge_lane(lane_manager, session_key) do
    with false <- LaneManager.nudge_if_starting(lane_manager, session_key) do
      LaneManager.ensure_lane(lane_manager, session_key)

      if Process.whereis(Tightbeam.LaneRegistry) do
        case Registry.lookup(Tightbeam.LaneRegistry, session_key) do
          [{pid, _}] -> if Process.alive?(pid), do: :ok, else: :lane_down
          [] -> :lane_down
        end
      else
        # A caller-supplied manager can accept the nudge without a registry.
        :ok
      end
    else
      true -> :manager_unavailable
    end
  catch
    :exit, {:noproc, {GenServer, :call, [^lane_manager, {:ensure_lane, ^session_key}, _]}}
    when lane_manager == LaneManager ->
      :manager_unavailable

    :exit, reason ->
      if match?(
           {:timeout, {GenServer, :call, [^lane_manager, {:ensure_lane, ^session_key}, _]}},
           reason
         ) and
           LaneManager.nudge_if_starting(lane_manager, session_key) do
        :manager_unavailable
      else
        Logger.warning(
          "lane nudge after a committed delivery to #{session_key} did not complete; " <>
            "the lane manager's next reconcile starts it: #{inspect(reason)}"
        )

        :lane_down
      end
  end

  @doc false
  defdelegate delivery_target(txn, session_key, gate), to: Tightbeam.Delivery

  @doc """
  Org options for client creation/tuning pickers (device-authed via
  GET /api/org-options): harnesses, the model catalog per host per harness,
  assimilated hosts, archetypes with their WHERE. Same data inspect gives
  agents — discovery beats documentation, for humans too.

  `models` is keyed by HOST first because entitlements are host-local: the
  picker must offer what the host the session will land on can actually run,
  not what the gateway's own account happens to hold.
  """
  @spec org_options() :: map()
  def org_options do
    base_dir = Tightbeam.BaseDir.configured()

    {models, partial} = picker_catalog(base_dir, Tightbeam.DB)

    %{
      harnesses: Enum.map(Harness.all(), & &1.wire_name()),
      models: models,
      hosts: base_dir |> Placement.hosts() |> Map.keys() |> Enum.sort(),
      archetypes:
        Enum.map(Archetypes.names(), fn name ->
          a = Archetypes.get(name)
          %{name: a.name, where: a.where, defaults: wire_defaults(a.defaults)}
        end)
    }
    |> maybe_put(:modelCatalogPartial, partial)
  end

  defp picker_catalog(base_dir, db) do
    snapshot = ModelCatalog.snapshot()
    catalog = Map.new(snapshot, fn {key, {entries, _health}} -> {key, entries} end)
    models = picker_models(base_dir, db, catalog)

    partial =
      Enum.reduce(snapshot, %{}, fn
        {{host, harness}, {_entries, {:incomplete, _freshness, _omitted}}}, acc ->
          if is_list(get_in(models, [host, harness])),
            do: Map.update(acc, host, %{harness => true}, &Map.put(&1, harness, true)),
            else: acc

        _, acc ->
          acc
      end)

    {models, if(partial != %{}, do: partial)}
  end

  # %{host => %{harness => [model]}} — the shape both pickers (org-options) and
  # inspect publish. Hosts come from the registry, so a host whose catalog is
  # still degraded appears with an empty list rather than vanishing.
  defp picker_models(base_dir, db, catalog) do
    base_dir
    |> Placement.hosts(db)
    |> Map.keys()
    |> Map.new(fn host ->
      {host,
       Map.new(Harness.all(), fn module ->
         wire = module.wire_name()

         {wire,
          catalog
          |> Map.get({host, wire}, [])
          |> known_models_when_empty(module)
          |> Enum.map(fn entry ->
            # PROJECTED, not spread: the catalog entry's internal shape (its
            # `family` key) stays inside. What crosses is the identity's named
            # fields plus the catalog facts a caller picks a model on.
            Map.merge(wire_model(entry), %{
              name: entry.display_name,
              display_name: entry.display_name,
              provider: entry.provider,
              max_input_tokens: entry.max_input_tokens,
              capabilities: entry.capabilities
            })
          end)}
       end)}
    end)
  end

  # A host whose live catalog has no entries (a subscription login, a failed
  # refresh) still shows the advisory known-model list. It is a list to pick
  # from, never a gate: the harness accepts or declines any id it is sent.
  defp known_models_when_empty([], module) do
    for {id, metadata} <- Tightbeam.KnownModels.Lookup.entries(module.wire_name()) do
      model = Model.parse_ref(id)

      %{
        family: model.family,
        context: model.context,
        name: id,
        display_name: id,
        efforts: metadata["efforts"] || [],
        max_input_tokens: metadata["max_input_tokens"],
        capabilities: %{},
        provider: module.credential_provider()
      }
    end
  end

  defp known_models_when_empty(entries, _module), do: entries

  @doc """
  SessionStatusPayload projection for the status route (gateway.ts
  `sessionStatus`): registry provenance + ledger run state (queue depth from
  pending turns) + per-harness capability advertisement from the model
  catalog. Nil for unknown sessions.
  """
  @spec session_status(String.t(), DB.server()) ::
          map() | nil | {:error, 503, String.t(), String.t()}
  def session_status(session_key, db \\ Tightbeam.DB), do: session_status(session_key, db, nil)

  defp session_status(session_key, db, config) do
    case Org.get(db, session_key) do
      nil ->
        nil

      session ->
        canonical_session = StateResources.session(session)
        enabled = not is_nil(Harness.enabled_module(session.harness))

        {catalog, catalog_health, runtime_projection, fast_projection, credential_kind} =
          session_status_runtime(config, db, session, enabled)

        {:ok, [[depth]]} =
          DB.query(
            db,
            "SELECT COUNT(*) FROM turns WHERE sessionKey = ?1 AND status IN ('queued','running')",
            [session_key]
          )

        running_turn_seq =
          case DB.query(
                 db,
                 "SELECT seq FROM turns WHERE sessionKey = ?1 AND status = 'running' ORDER BY seq LIMIT 1",
                 [session_key]
               ) do
            {:ok, [[seq]]} -> seq
            {:ok, []} -> nil
          end

        {last_turn_error, last_turn_seq} =
          case DB.query(
                 db,
                 "SELECT seq,status,error FROM turns WHERE sessionKey = ?1 ORDER BY seq DESC LIMIT 1",
                 [session_key]
               ) do
            {:ok, [[seq, status, error]]} when status in ["failed", "failed_unknown"] ->
              {error, seq}

            _ ->
              {nil, nil}
          end

        role_model_choices =
          if last_turn_seq, do: stored_role_model_choices(db, session_key, last_turn_seq)

        archetype = Archetypes.get(session.archetype) || Archetypes.builtin_default()

        model_preferences =
          case archetype.model_preferences do
            [] -> nil
            preferences -> Enum.map(preferences, &wire_preference/1)
          end

        unsupported = fn reason -> %{supported: false, reason: reason} end
        runtime_model = runtime_projection.model

        # The session's own model list falls back to the known models exactly
        # as the org-options picker does; it stays advisory.
        listed =
          if enabled,
            do: known_models_when_empty(catalog, Harness.enabled_module(session.harness)),
            else: catalog

        retired_subscription? =
          Harness.retired_subscription_catalog?(session.harness, catalog_health)

        current_efforts =
          case runtime_model &&
                 Enum.find(catalog, &ModelCatalog.names_same_model?(&1, runtime_model)) do
            nil ->
              metadata =
                cond do
                  is_nil(runtime_model) ->
                    nil

                  retired_subscription? ->
                    Tightbeam.KnownModels.Lookup.bundled(session.harness, runtime_model)

                  true ->
                    Tightbeam.KnownModels.Lookup.lookup(session.harness, runtime_model)
                end

              case metadata do
                %{"efforts" => efforts} when is_list(efforts) -> efforts
                _ -> nil
              end

            entry ->
              entry.efforts
          end

        reasoning_capability =
          case current_efforts do
            efforts when efforts in [nil, []] ->
              reason =
                cond do
                  is_nil(runtime_model) ->
                    "current model is unknown"

                  is_nil(efforts) and
                      true ->
                    "current model effort tiers are unknown"

                  true ->
                    "current model has no effort tiers"
                end

              unsupported.(reason)

            efforts ->
              %{
                supported: true,
                options: Enum.map(efforts, &%{title: &1, value: &1, enabled: true})
              }
          end

        fast_capability =
          case fast_projection.fast_status do
            "known" -> %{supported: true}
            "unsupported" -> unsupported.("resident adapter does not advertise Fast")
            "unknown" -> unsupported.("live runtime configuration is unavailable")
          end

        payload = %{
          # sessionKey is REQUIRED by the client's SessionStatus decoder — its
          # absence fails the whole decode and the model footer never
          # populates (found live; the TS reference omitted it too).
          sessionKey: session_key,
          display: %{
            # `model` is the row IDENTITY this seam issues (see `wire_model/1`):
            # the footer displays it verbatim when it cannot match a catalog row,
            # and matches it against the catalog rows for the current-model
            # checkmark. The identity's FIELDS travel beside it, named, and are
            # what a caller reads or sends back.
            model: (runtime_model && wire_identity(runtime_model)) || "unknown",
            modelFamily: runtime_model && runtime_model.family,
            modelContext: runtime_model && runtime_model.context,
            modelLabel: runtime_projection.label,
            modelPreferences: model_preferences,
            provider: session.provider,
            harness: session.harness,
            host: session.host,
            credentialKind: credential_kind,
            account:
              Map.get(Tightbeam.SessionAccountPins.accounts(db, [session_key]), session_key),
            authMode: nil,
            reasoningLevel: runtime_model && runtime_model.effort,
            thinkingLevel: nil,
            fastMode: fast_projection.fast,
            mode: nil,
            verbosity: nil
          },
          run: %{
            state: if(depth > 0, do: "running", else: "idle"),
            runId: nil,
            messageId: nil,
            startedAt: nil,
            queueDepth: depth,
            turnSeq: running_turn_seq
          },
          context: nil,
          approval: nil,
          capabilities: %{
            cancelCurrentRun: %{supported: true},
            steerCurrentRun: steer_capability(db, session, enabled),
            setModel:
              if enabled do
                %{
                  supported: true,
                  options:
                    Enum.map(
                      listed,
                      &Map.merge(
                        %{title: &1.name, value: wire_identity(&1), enabled: true},
                        wire_model(&1)
                      )
                    )
                }
              else
                unsupported.("resident harness is not enabled")
              end,
            setThinking: unsupported.("thinking control lands in a later milestone"),
            setReasoning: reasoning_capability,
            setFastMode: fast_capability,
            setMode: unsupported.("sessions run YOLO"),
            setHarness: canonical_session["capabilities"]["setHarness"],
            setVerbosity: unsupported.("not supported"),
            canCancelCurrentRun: true,
            canChangeModel: enabled,
            canChangeReasoning: current_efforts not in [nil, []],
            canChangeFastMode: fast_projection.fast_status == "known",
            canChangeVerbosity: false,
            readOnlyStatus: false
          },
          modelCatalog:
            %{
              available: enabled,
              # Client Model decoder REQUIRES id + provider + ref (id is the
              # stable identity; ref doubles as it here). One row per vendor
              # model — including each context variant, which is part of the
              # identity — with the effort tier owned by the reasoning picker.
              # `model`/`context`/`efforts` are the row's named fields.
              models:
                Enum.map(
                  listed,
                  &Map.merge(
                    %{name: &1.name, provider: Atom.to_string(&1.provider)},
                    wire_model(&1)
                  )
                )
            }
            |> maybe_put(:partial, if(match?({:incomplete, _, _}, catalog_health), do: true)),
          runtimeStatus: runtime_projection.status,
          runtimeChanges: Tightbeam.RuntimeChanges.status(db, session_key),
          lastTurnError: last_turn_error,
          runningStatus:
            if(runtime_projection.status == "known",
              do: "known",
              else: "not reported by #{session.harness}"
            ),
          fastStatus: fast_projection.fast_status,
          fast: fast_projection.fast,
          fastPersistence: "ephemeral",
          configuredProjection: published_identity(session.model)
        }

        payload =
          if is_list(role_model_choices),
            do: Map.put(payload, :roleModelChoices, role_model_choices),
            else: payload

        case credential_kind do
          {:error, reason} ->
            {:error, 503, "credential_store_unreadable", describe_error(reason)}

          _kind ->
            payload
        end
    end
  end

  # Steering is a property of the running adapter process: its harness plugin
  # decided it from that adapter's own initialize reply.
  defp steer_capability(db, session, enabled) do
    cond do
      not enabled ->
        %{
          supported: false,
          attachmentsSupported: false,
          reason: "resident harness is not enabled"
        }

      true ->
        with {:ok, adapter, _generation} <- resident_adapter(db, session),
             {:supported, protocol} <- Adapter.steering(adapter) do
          %{supported: true, attachmentsSupported: protocol.attachments_supported?()}
        else
          {:unsupported, reason} ->
            %{supported: false, attachmentsSupported: false, reason: reason}

          _ ->
            %{
              supported: false,
              attachmentsSupported: false,
              reason: "no running adapter reports steering"
            }
        end
    end
  end

  defp session_status_runtime(config, db, session, true) do
    _ = ensure_status_residency(config, db, session)
    {catalog, health} = ModelCatalog.get(session.host, session.harness, ModelCatalog)

    {catalog, health, live_runtime_projection(db, session), live_fast_projection(db, session),
     credential_kind(session)}
  end

  defp session_status_runtime(_config, _db, session, false) do
    {[], :unavailable, %{status: "unknown", model: nil, label: nil},
     %{fast: nil, fast_status: "unknown"}, dormant_credential_kind(session)}
  end

  defp dormant_credential_kind(session) do
    with module when not is_nil(module) <- Harness.known_module(session.harness),
         provider when not is_nil(provider) <-
           Enum.find(Harness.credential_providers(module), fn provider ->
             session.provider == Atom.to_string(provider)
           end) do
      credential_kind(session.host, provider)
    end
  end

  defp live_runtime_projection(db, session) do
    with %{harness_session_id: sid} <- Org.current_pointer(db, session.session_key),
         {:ok, adapter, _generation} <- resident_adapter(db, session),
         true <- Adapter.knows_session?(adapter, sid),
         {:ok, %Model{} = model} <- Adapter.current_model(adapter, sid) do
      %{status: "known", model: model, label: Adapter.current_model_label(adapter, sid)}
    else
      _ -> %{status: "unknown", model: nil, label: nil}
    end
  end

  # Status is a live-runtime claim, so a cold adapter must enter through the
  # same create/load seam as the next turn before status can call anything
  # "known". A busy lane stays unknown: status never jumps ahead of a filed
  # turn, and the turn itself will perform the same residency work.
  defp ensure_status_residency(nil, _db, _session), do: :not_requested

  defp ensure_status_residency(config, db, session) do
    pointer = Org.current_pointer(db, session.session_key)

    with {:needs_residency, true} <-
           {:needs_residency, not resident_pointer?(db, session, pointer)},
         {:ok, result} <-
           at_session_turn_boundary(config, session.session_key, fn ->
             run_session_mutation(session.session_key, fn ->
               route = turn_route(config, db, session)

               with {:ok, adapter, generation} <- checkout_adapter(session, config, route),
                    {:ok, sid} <-
                      harness_session(config, db, adapter, generation, session, nil, route),
                    {:ok, %Model{}} <- Adapter.current_model(adapter, sid) do
                 :ok
               end
             end)
           end) do
      result
    else
      {:needs_residency, false} -> :already_resident
      _ -> :unknown
    end
  end

  defp resident_pointer?(_db, _session, nil), do: false

  defp resident_pointer?(db, session, pointer) do
    with {:ok, adapter, _generation} <- resident_adapter(db, session) do
      Adapter.knows_session?(adapter, pointer.harness_session_id)
    else
      _ -> false
    end
  end

  # A catalog entry's wire/vendor identity. The entry holds the fields; this is
  # the one line of text a client needs to name the row back to us.
  @doc false
  # THE WIRE SEAM's projection of a model identity, both halves in one place.
  #
  # `model`/`context`/`efforts` are the named fields the caller receives.
  #
  # `id`/`ref` is one line of text because the client's decoder has ONE slot for
  # a model's stable identity and must tell two context variants of one family
  # apart. It is this seam's line format and nothing downstream parses it — a
  # value coming back is sent as named, without a catalog lookup. It is spelled
  # the way the vendor spells the model so a human can use it in a picker.
  # ASSUMED, and it is the vendor's to keep: a family name contains no literal
  # bracket. The `model` slot's two readings — a family, or a family carrying a
  # context variant — both depend on it. A vendor that broke it would have
  # broken its own identifiers first.
  def wire_model(entry) do
    identity = wire_identity(entry)

    %{
      id: identity,
      # DELETE `ref` once the client decoder stops requiring both: it is a
      # duplicate of `id` and exists for no other reason.
      ref: identity,
      model: entry.family,
      context: entry.context,
      efforts: entry.efforts
    }
  end

  # The inbound half of `wire_model/1`, and the one place a caller's named
  # fields become an identity.
  #
  # A named model is sent in the caller's spelling. Omitted effort and context
  # stay omitted for that selection; a partial effort-only selection still
  # completes against the configured default model.
  defp resolve_selection(_host, _harness, params, base) do
    params |> Model.named_fields() |> complete(base)
  end

  # Inheritance fills only what the caller left ABSENT. A key that is present
  # — even holding nil — is the caller's answer and is taken as given.
  defp complete(fields, base) when map_size(fields) == 0, do: base

  defp complete(fields, base) when not is_map_key(fields, :family) do
    case base do
      %Model{} = base ->
        %{
          base
          | effort: named_or(fields, :effort, base.effort),
            context: named_or(fields, :context, base.context)
        }

      _ ->
        nil
    end
  end

  defp complete(%{family: family} = fields, _base) do
    %Model{
      family: family,
      effort: Map.get(fields, :effort),
      context: Map.get(fields, :context)
    }
  end

  defp named_or(fields, key, fallback) do
    case Map.fetch(fields, key) do
      {:ok, named} -> named
      :error -> fallback || nil
    end
  end

  # The one home for a published selection IN THIS MODULE — `model` the family,
  # `context` the vendor's window variant, `effort` ours. Five call sites:
  # `inspect_session/1`, the tune and adjudication responses,
  # `wire_preference/1`, `wire_defaults/1`.
  #
  # SCOPED DELIBERATELY, because a wider claim here has now been false three
  # times. Two other kinds of projection publish the same trio and do NOT come
  # through here:
  #
  #   - the catalog ROW (`wire_model/1`) names a model rather than a choice: it
  #     carries `efforts`, what MAY be asked, where a selection carries the one
  #     `effort` that WAS.
  #   - turn provenance (`Toplines.minds/1`, `Transcript`, `JobTrace`) reads
  #     three COLUMNS and never holds a `%Model{}` at all.
  #
  # Both would have to build a struct only to flatten it again. Narrowing the
  # claim costs nothing; leaving it wide invites the next reader to trust it
  # further than it goes.
  #
  # A packed value alone would make a consumer split the string to recover the
  # context, which is the parsing this refactor exists to end — the rendering
  # belongs only where one line of text is structurally required, and that is
  # the row's `id`.
  defp published_identity(nil), do: %{model: nil, context: nil, effort: nil}

  defp published_identity(%Model{} = model),
    do: %{model: model.family, context: model.context, effort: model.effort}

  # LOAD-BEARING: family and context ONLY. The whole dual representation rests
  # on effort never reaching this slot — a bracket here can then mean exactly
  # one thing, and the 1M collision needed two meanings competing for it.
  # Rendering effort into this would silently restore that collision.
  #
  # The guard is the round-trip test in gateway_test.exs, "an issued row
  # identity echoed back resolves to that row's fields", which asserts the
  # effort came from the session and never from the id. It looks redundant
  # beside the catalog tests; it is not. Do not delete it.
  defp wire_identity(%{family: family, context: context}),
    do: Model.to_ref(Model.new(family, context: context))

  # Archetype defaults cross the wire as named fields. A stored default is a
  # `%Model{}`, and publishing it raw would put `__struct__` and `family` — an
  # INTERNAL shape — into a client payload (and fail JSON encoding outright).
  defp wire_defaults(%{model: %Model{} = model} = defaults),
    do: Map.merge(defaults, published_identity(model))

  defp wire_defaults(defaults), do: defaults

  # A stored preference crosses as named fields, like every other identity on
  # this seam. It carries no `id`: a preference names a model the org prefers,
  # not a row in some host's catalog.
  defp wire_preference(%Model{} = model), do: published_identity(model)

  defp role_model_choice_wire(%{model: %Model{} = model, harness: harness}) do
    %{"model" => model.family}
    |> put_optional_choice_field("harness", harness)
    |> put_optional_choice_field("context", model.context)
    |> put_optional_choice_field("effort", model.effort)
  end

  defp put_optional_choice_field(choice, _key, nil), do: choice
  defp put_optional_choice_field(choice, key, value), do: Map.put(choice, key, value)

  # An agent reading `inspect` sees the identity as FIELDS, the same way it
  # supplies them back on spawn.
  defp inspect_session(session, associations, fyis, accounts) do
    item =
      session
      |> Map.take([
        :session_key,
        :display_name,
        :handle,
        :archetype,
        :host,
        :harness,
        :origin,
        :spawned_by,
        :current_parent,
        :topology_parent,
        :state,
        :created_at
      ])
      |> Map.merge(published_identity(session.model))
      |> Map.put(:capabilities, StateResources.session(session)["capabilities"])

    item =
      item
      |> Map.put(:po_association, Map.get(associations, session.session_key))
      |> Map.put(:account, Map.get(accounts, session.session_key))

    case Map.get(fyis, session.session_key) do
      nil -> item
      fyi -> Map.put(item, :fyi, fyi)
    end
  end

  # A catalog entry for a reader who has to pick one — an operator reading a
  # refusal, an adjudicator reading a brief. Fields are named, because what the
  # reader must produce next is flags, not a packed string.

  # Which KIND of credential this session's turns actually run on — an API key or
  # a subscription. A fact about {the session's host, its harness's provider},
  # read HERE rather than stored on the session row: a stored value would go
  # stale the moment the host is re-onboarded on the other kind, and a client
  # seeing that flip is the point.
  #
  # Absence is its own value, not a missing field: "none" says there is no
  # credential on that host for that provider, which is a different sentence from
  # "there is one and it stopped working" — and a client watching the field
  # simply vanish could not tell either from a decoder change.
  defp credential_kind(session),
    do: credential_kind(session.host, session_credential_provider(session))

  defp credential_kind(host, provider) do
    case Harness.account_module(provider) do
      nil -> nil
      module -> Harness.fixed_credential_kind(module)
    end
    |> case do
      nil -> stored_credential_kind(host, provider)
      # The adapter's fixed kind; authentication state is separate.
      kind -> wire_credential_kind(kind)
    end
  end

  defp stored_credential_kind(host, provider) do
    server = Tightbeam.Credentials.server(host)

    case GenServer.whereis(server) do
      nil ->
        wire_credential_kind(:none)

      _pid ->
        case Tightbeam.Credentials.kind(provider, server) do
          {:error, reason} -> {:error, reason}
          kind -> wire_credential_kind(kind)
        end
    end
  end

  # DO NOT "simplify" this into an atom passthrough. `Router.wire_value/1` lower-
  # camelizes KEYS only; an atom VALUE encodes verbatim, so `:api_key` would
  # reach the client as "api_key" and its decoder would fall through to whatever
  # it does with an unknown kind. The camelizer is not doing this work and cannot
  # be made to. The wire vocabulary is stated once, here.
  defp wire_credential_kind(:api_key), do: "apiKey"
  defp wire_credential_kind(:subscription), do: "subscription"
  defp wire_credential_kind(:none), do: "none"

  defp session_credential_provider(session),
    do: Harness.session_credential_provider(session.harness, session)

  defp defaults(config, db) do
    module = Harness.module!(config.default_harness)
    harness = module.id()
    model = config.default_model

    %{
      # Invariant: only omitted archetypes consult the org default; an explicit
      # spawn archetype is never replaced by organization policy.
      archetype: Org.get_setting(db, "default-archetype") || "default",
      base_dir: config.base_dir,
      harness: harness,
      provider: fn -> default_seed_provider(config, module, model) end,
      model: model
    }
  end

  defp install_cli_bin(base_dir) do
    bin_dir = Path.join(base_dir, "bin")
    File.mkdir_p!(bin_dir)
    wrapper = Path.join(bin_dir, "tightbeam")

    # TWO LAYOUTS SHIP A CLI, and this used to know only one of them. A release
    # install carries the compiled CLI as the npm package's own bin — a sibling
    # of the release root the running gateway can locate exactly — while a
    # source checkout builds it under cli/target. Knowing only the source path
    # meant every release install seeded a wrapper pointing at a directory that
    # does not exist there, telling a toolchain-free customer to run cargo:
    # found by BOTH first-install agents, macOS and linux, within minutes of
    # each other (2026-08-04). Not a fallback between implementations — both
    # candidates are the same binary, differing only in who compiled it.
    candidates =
      case System.get_env("RELEASE_ROOT") do
        nil -> []
        release_root -> [Path.expand("../bin/tightbeam", release_root)]
      end ++ [Path.expand("cli/target/release/tightbeam", File.cwd!())]

    case Enum.find(candidates, &File.exists?/1) do
      rust_cli when is_binary(rust_cli) ->
        # Removed first, not copied over. On macOS, writing into an existing Mach-O
        # invalidates its code signature and the kernel SIGKILLs it on exec -- exit 137,
        # no output, indistinguishable from a corrupt build. Observed while replacing
        # this very wrapper by hand.
        File.rm(wrapper)
        File.cp!(rust_cli, wrapper)
        write_cli_build_marker(rust_cli, wrapper)

      nil ->
        # There is NO fallback to another implementation (a retired one used to
        # live here and only ever fired where nobody was watching). The refusal
        # names every place a CLI could have been.
        Logger.warning(
          "tightbeam CLI not found (looked for #{Enum.join(candidates, ", ")}), so " <>
            "#{wrapper} will refuse to run. On a source checkout, build it with: " <>
            "cargo build --release --manifest-path cli/Cargo.toml"
        )

        File.write!(wrapper, refusing_wrapper(candidates))
    end

    File.chmod!(wrapper, 0o755)
    install_bundled_harklight_agent(base_dir)
    Enum.each(Harness.all(), fn module -> :ok = module.install_cli_projection(bin_dir) end)

    bin_dir
  end

  # The copy is outside its package, so it cannot read the package's release
  # provenance. `.tightbeam-build` beside it (`<tag> <sha256>`, as assimilate and
  # update-clients write beside a satellite CLI) tells it which release build it
  # is, so `tightbeam update-clients` run from here tells two builds of one
  # version apart. A CLI from a package without provenance gets no marker.
  defp write_cli_build_marker(source, wrapper) do
    marker = Path.join(Path.dirname(wrapper), ".tightbeam-build")
    provenance = Path.join(Path.dirname(Path.dirname(source)), "release-provenance.json")

    with {:ok, body} <- File.read(provenance),
         {:ok, %{"tag" => tag}} when is_binary(tag) <- JSON.decode(body) do
      sha256 = :crypto.hash(:sha256, File.read!(wrapper)) |> Base.encode16(case: :lower)
      staged = marker <> ".update-#{System.pid()}"
      File.write!(staged, "#{tag} #{sha256}\n")
      File.rename!(staged, marker)
    else
      _ -> File.rm(marker)
    end
  end

  # The copied CLI runs `tightbeam harklight-agent` from `../libexec`, so the
  # packaged Agent travels with it. libexec is on no PATH.
  defp install_bundled_harklight_agent(base_dir) do
    if source = Tightbeam.BundledHarklightAgent.path() do
      destination = Path.join([base_dir, "libexec", "harklight-agent"])
      File.mkdir_p!(Path.dirname(destination))
      # Removed first for the same code-signature reason as the CLI above.
      File.rm(destination)

      if File.regular?(source) do
        File.cp!(source, destination)
        File.chmod!(destination, 0o755)
      else
        Logger.warning(Tightbeam.BundledHarklightAgent.missing_message())
      end
    end
  end

  # `bin/tightbeam` still EXISTS when the CLI was not built, because its absence
  # is itself confusing — but it does exactly one thing: say what is missing and
  # how to build it.
  defp refusing_wrapper(candidates) do
    # Paths ride inside SINGLE quotes with the only metacharacter a single-quoted
    # sh string has — the quote itself — escaped. Double quotes left `$()`,
    # backticks and `"` live: a hostile-or-merely-odd base_dir path would EXECUTE
    # on invocation instead of reliably reporting and exiting 127.
    quoted = fn path -> "'" <> String.replace(path, "'", "'\\''") <> "'" end

    """
    #!/bin/sh
    echo "tightbeam CLI is not installed: none of these existed when the gateway booted:" >&2
    #{Enum.map_join(candidates, "\n", fn c -> "echo \"  \"#{quoted.(c)} >&2" end)}
    echo "On a source checkout, build it with: cargo build --release --manifest-path cli/Cargo.toml" >&2
    exit 127
    """
  end

  @doc false
  def turn_prompt_content(db, turn, session_key, harness, base_dir) do
    case Org.get(db, session_key) do
      %{} = session ->
        session = Map.put(session, :harness, harness)

        prepare_turn_prompt_content(db, turn, session, %{db: db, base_dir: base_dir}).content

      _ ->
        turn.prompt
    end
  end

  @doc false
  def prepare_turn_prompt_content(db, turn, session, config) do
    prepared =
      Enum.flat_map(turn_human_messages(db, turn, session.session_key), fn message ->
        message.attachments
        |> Enum.with_index(1)
        |> Enum.map(fn {attachment, index} ->
          prepare_turn_attachment(db, config, session, message, attachment, index)
        end)
      end)

    entries = Enum.map(prepared, fn item -> {item.label, item.block} end)

    attempts =
      prepared
      |> Enum.map(& &1.attempt)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&Map.put(&1, :session_key, session.session_key))

    %{
      content:
        if(entries == [],
          do: turn.prompt,
          else: append_turn_attachment_labels(turn.prompt, entries)
        ),
      attempts: attempts
    }
  end

  defp prompt_with_attachment_outcomes(db, prepared, prompt) do
    try do
      result = prompt.()
      outcome = if match?({:ok, _}, result), do: :accepted, else: :unknown
      persist_attachment_attempts(db, prepared.attempts, outcome)
      result
    rescue
      error ->
        persist_attachment_attempts(db, prepared.attempts, :unknown)
        reraise error, __STACKTRACE__
    catch
      kind, reason ->
        persist_attachment_attempts(db, prepared.attempts, :unknown)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp prompt_turn(config, db, turn, runtime, prepared, path_plan, trace_dispatch) do
    %{adapter: adapter, harness_session_id: sid, session: session, generation: generation} =
      runtime

    notes = Tightbeam.PathNotes.notes(path_plan)

    prompt = fn session_id, event_key, input ->
      Adapter.prompt(adapter, session_id, Tightbeam.PathNotes.append(input.content, notes),
        trace_dispatch: &trace_dispatch.(&1, event_key),
        session_key: turn.session_key,
        turn_seq: turn.seq
      )
    end

    prompt_with_attachment_outcomes(db, prepared, fn ->
      result = prompt.(sid, "prompt:dispatched", prepared)

      with {:error, reason} <- result,
           true <- Harness.unused_conversation_lost?(session.harness, reason) do
        fresh =
          with_session_mutation_lock(session.session_key, fn ->
            session = %{session | model: Org.get(db, session.session_key).model}

            harness_session(
              config,
              db,
              adapter,
              generation,
              session,
              turn.seq,
              turn,
              {sid, reason}
            )
          end)

        # A switch handoff already bound to this message is reused. A
        # replacement can also have captured a handoff for this very turn.
        input = %{prepared | content: prepared.incoming_content}

        with {:ok, fresh_sid} <- fresh,
             {:ok, retry} <- prepare_switch_context(db, turn, session, input, config) do
          prompt.(fresh_sid, "prompt:dispatched:replacement", retry)
        end
      else
        _ -> result
      end
    end)
  end

  defp persist_attachment_attempts(_db, [], _outcome), do: :ok

  defp persist_attachment_attempts(db, attempts, outcome) do
    AttachmentDelivery.record_attempts(db, attempts, outcome)
  rescue
    error ->
      Logger.error(
        "attachment delivery outcome could not be persisted: #{Exception.message(error)}"
      )

      :ok
  end

  defp prepare_turn_with_switch_context(
         db,
         turn,
         session,
         identity_refresh_revision,
         config
       ) do
    prepared =
      prepare_turn_prompt_content(
        db,
        assignment_identity_refresh_brief(turn, identity_refresh_revision),
        session,
        config
      )

    prepare_switch_context(
      db,
      turn,
      session,
      Map.put(prepared, :incoming_content, prepared.content),
      config
    )
  end

  defp prepare_switch_context(db, turn, session, prepared, config) do
    coordinator = Map.get(config, :adapter_coordinator, AdapterCoordinator)

    compactor_call = fn compactor, input, instructions ->
      cwd = Placement.holder_workdir(config, session)

      harness_switch_compactor_call(
        coordinator,
        session.host,
        cwd,
        compactor,
        input,
        instructions
      )
    end

    config =
      config
      |> Map.put_new(
        :harness_switch_context,
        Application.get_env(:tightbeam, :harness_switch_context, %{})
      )
      |> Map.put(:harness_switch_compactor_call, compactor_call)

    case HarnessSwitchContext.prepare_turn(db, turn, session, prepared, config) do
      {:ok, prepared_turn} -> {:ok, Map.put(prepared, :content, prepared_turn.prompt)}
      {:error, reason} -> {:error, {:context, reason}}
    end
  end

  @doc false
  def harness_switch_compactor_call(coordinator, host, cwd, compactor, input, instructions) do
    harness_switch_compactor_call(
      coordinator,
      host,
      cwd,
      compactor,
      input,
      instructions,
      @harness_switch_compactor_attempt_ms
    )
  end

  @doc false
  def harness_switch_compactor_call(
        coordinator,
        host,
        cwd,
        compactor,
        input,
        instructions,
        timeout
      )
      when is_integer(timeout) and timeout in 1..@harness_switch_compactor_attempt_ms do
    deadline = System.monotonic_time(:millisecond) + timeout

    with true <- HarnessSwitchContext.supported_compactor_route?(compactor),
         harness <- compactor.harness,
         model when is_binary(model) <- compactor.model,
         key <- {harness.id(), Map.get(compactor, :account_slot, "shared"), host},
         {:ok, adapter, _generation} <- compactor_checkout(coordinator, key, deadline) do
      selected_model =
        Model.new(model,
          effort: Map.get(compactor, :effort),
          context: Map.get(compactor, :context)
        )

      open_deadline =
        min(System.monotonic_time(:millisecond) + @harness_switch_compactor_open_ms, deadline)

      case Adapter.start_refusal(
             Adapter.new_compactor_session(
               adapter,
               selected_model,
               cwd,
               instructions,
               open_deadline
             )
           ) do
        {:ok, acp_session_id} ->
          prompt_timeout =
            min(@harness_switch_compactor_timeout_ms, compactor_remaining(deadline) - 17_000)

          prompt_result =
            if prompt_timeout > 0 do
              Adapter.prompt(adapter, acp_session_id, input, timeout: prompt_timeout)
            else
              {:error, :timeout}
            end

          close_timeout =
            min(
              @harness_switch_compactor_close_timeout_ms,
              max(1, compactor_remaining(deadline) - 5_000)
            )

          close_result =
            Adapter.close_session(adapter, acp_session_id, request_timeout: close_timeout)

          compactor_result(prompt_result, close_result, compactor, selected_model, input)

        {:error, reason} ->
          {:error, {:session_create_failed, reason}}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :route_unavailable}
    end
  end

  defp compactor_checkout(coordinator, key, deadline) do
    timeout = min(@harness_switch_compactor_checkout_ms, compactor_remaining(deadline))
    AdapterCoordinator.adapter_for_compaction(coordinator, key, timeout)
  end

  defp compactor_remaining(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

  defp compactor_result(
         {:ok, %{stop_reason: "end_turn", text: text}},
         :ok,
         compactor,
         selected_model,
         input
       )
       when is_binary(text) and byte_size(text) > 0 do
    {:ok, text,
     %{
       route: Atom.to_string(compactor.route),
       model: Model.to_ref(selected_model),
       input_bytes: byte_size(input),
       output_bytes: byte_size(text)
     }}
  end

  defp compactor_result(prompt_result, close_result, _compactor, _model, _input)
       when prompt_result in [
              {:error, :timeout},
              {:error, :prompt_timeout},
              {:error, {:acp_request_not_dispatched, :prompt_timeout}}
            ],
       do: compactor_timeout(close_result)

  defp compactor_result(
         {:error, {:prompt_interrupted, {:cancel_unacknowledged, _session_id}}},
         close_result,
         _compactor,
         _model,
         _input
       ),
       do: compactor_timeout(close_result)

  defp compactor_result({:error, reason}, _close_result, _compactor, _model, _input),
    do: {:error, {:prompt_failed, reason}}

  defp compactor_result(
         {:ok, %{stop_reason: "end_turn", text: text}},
         {:error, reason},
         _compactor,
         _model,
         _input
       )
       when is_binary(text) and byte_size(text) > 0,
       do: {:error, {:session_close_failed, reason}}

  defp compactor_result(_prompt_result, _close_result, _compactor, _model, _input),
    do: {:error, :incomplete_or_unusable_response}

  defp compactor_timeout(:ok), do: {:error, :timeout}
  defp compactor_timeout({:error, reason}), do: {:error, {:timeout_cleanup_failed, reason}}

  defp turn_human_messages(db, turn, session_key) do
    rows =
      case DB.query(
             db,
             """
             SELECT message.id,message.seq,message.clientMessageId,message.attachments,member.publicationSeq
             FROM wakes AS source
             JOIN messages AS message
               ON message.sessionKey=?2
              AND message.deviceId=json_extract(source.sourceClientIdentity,'$.deviceId')
              AND message.clientMessageId=json_extract(source.sourceClientIdentity,'$.clientMessageId')
             LEFT JOIN notice_batch_members AS member
               ON member.sourceWakeId=source.wakeId AND member.state='included'
             WHERE source.deliveredTurnSeq=?1
               AND source.sourceClientIdentity IS NOT NULL
               AND source.origin LIKE 'user:%'
             ORDER BY COALESCE(member.publicationSeq,message.seq),message.seq
             """,
             [turn.seq, session_key]
           ) do
        {:ok, rows} -> rows
      end

    case rows do
      [] ->
        case Projection.get(db, turn.message_id) do
          %{role: "user"} = message ->
            [
              %{
                id: message.id,
                seq: message.seq,
                client_message_id: message.client_message_id,
                attachments: message.attachments
              }
            ]

          _ ->
            []
        end

      rows ->
        Enum.map(rows, fn [id, seq, client_message_id, encoded_attachments, publication_seq] ->
          %{
            id: id,
            seq: seq,
            client_message_id: client_message_id,
            attachments: JSON.decode!(encoded_attachments),
            publication_seq: publication_seq
          }
        end)
    end
  end

  defp prepare_turn_attachment(db, config, session, message, attachment, index) do
    marker =
      case Map.get(message, :publication_seq) do
        publication_seq when is_integer(publication_seq) -> "[#{publication_seq}]"
        _ -> "message [#{message.seq}]"
      end

    filename = attachment["filename"]
    mime_type = attachment["mimeType"]
    asset_id = attachment["assetId"]
    base_label = "#{marker} attachment #{index} #{inspect(filename)}"

    with %{} = asset <- Assets.get(db, asset_id) do
      label = "#{base_label} (#{mime_type}, #{asset.size} bytes): "

      if mime_type in ["image/jpeg", "image/png"] do
        prepare_inline_image(config, message, label, asset, mime_type, asset_id)
      else
        prepare_original_file(config, session, message, label, asset, filename, asset_id, index)
      end
    else
      nil ->
        attachment_entry(
          message,
          base_label <>
            " (#{mime_type}, size unknown): unavailable: the stored attachment could not be found.",
          nil,
          asset_id,
          "not-delivered",
          %{
            code: "attachment-unavailable",
            message: "The stored attachment metadata is unavailable."
          }
        )
    end
  end

  defp prepare_inline_image(config, message, label, asset, mime_type, asset_id) do
    source = Assets.file_path(config.base_dir, asset_id)
    limit = AttachmentDelivery.max_deliverable_bytes()

    case File.stat(source) do
      {:ok, %{size: size}} when size > limit ->
        attachment_entry(
          message,
          label <> "unavailable: this file exceeds the delivery limit.",
          nil,
          asset_id,
          "not-delivered",
          %{code: "over-limit", message: "This file exceeds the delivery limit."}
        )

      {:ok, %{size: size}} when size != asset.size ->
        attachment_entry(
          message,
          label <> "unavailable: the stored attachment bytes could not be verified.",
          nil,
          asset_id,
          "unknown",
          %{
            code: "assessment-unavailable",
            message: AttachmentDelivery.assessment_unavailable_message()
          }
        )

      {:ok, %{size: size}} ->
        case File.read(source) do
          {:ok, bytes} when byte_size(bytes) == size ->
            attachment_entry(
              message,
              label <> "included inline.",
              %{type: "image", data: Base.encode64(bytes), mimeType: mime_type},
              asset_id,
              "delivered",
              nil
            )

          _ ->
            attachment_entry(
              message,
              label <> "unavailable: the stored attachment bytes could not be verified.",
              nil,
              asset_id,
              "unknown",
              %{
                code: "assessment-unavailable",
                message: AttachmentDelivery.assessment_unavailable_message()
              }
            )
        end

      {:error, :enoent} ->
        attachment_entry(
          message,
          label <> "unavailable: the stored attachment bytes could not be read.",
          nil,
          asset_id,
          "not-delivered",
          %{
            code: "attachment-unavailable",
            message: "The stored attachment bytes are unavailable."
          }
        )

      {:error, reason} ->
        Logger.warning("Attachment inline image stat failed (#{reason})")

        attachment_entry(
          message,
          label <> "unavailable: the stored attachment bytes could not be read.",
          nil,
          asset_id,
          "unknown",
          %{
            code: "assessment-unavailable",
            message: AttachmentDelivery.assessment_unavailable_message()
          }
        )
    end
  end

  # Only the reason's class: an atom, or the tag of a tagged tuple. Never a
  # path, host output or file content.
  defp attachment_failure_class(reason) when is_atom(reason), do: reason
  defp attachment_failure_class({tag, _detail}) when is_atom(tag), do: tag
  defp attachment_failure_class(_reason), do: :unclassified

  defp prepare_original_file(config, session, message, label, asset, filename, asset_id, index) do
    source = Assets.file_path(config.base_dir, asset_id)
    limit = AttachmentDelivery.max_deliverable_bytes()

    case File.stat(source) do
      {:ok, %{size: size}} when size <= limit and size == asset.size ->
        case Placement.deliver_attachment(config, session, message.id, source, index, filename) do
          {:ok, agent_path, _sha256} ->
            attachment_entry(
              message,
              label <> "original file bytes are available at #{agent_path}.",
              nil,
              asset_id,
              "delivered",
              nil
            )

          {:error, reason} ->
            Logger.warning(
              "Attachment transfer to the agent workspace failed (#{attachment_failure_class(reason)})"
            )

            attachment_entry(
              message,
              label <>
                "unavailable: the original file could not be transferred to the agent workspace.",
              nil,
              asset_id,
              "not-delivered",
              %{
                code: "transfer-failed",
                message: "This file could not be delivered to the agent."
              }
            )
        end

      {:ok, %{size: size}} when size > limit ->
        attachment_entry(
          message,
          label <> "unavailable: this file exceeds the delivery limit.",
          nil,
          asset_id,
          "not-delivered",
          %{code: "over-limit", message: "This file exceeds the delivery limit."}
        )

      {:ok, _stat} ->
        attachment_entry(
          message,
          label <> "unavailable: the stored attachment bytes could not be verified.",
          nil,
          asset_id,
          "unknown",
          %{
            code: "assessment-unavailable",
            message: AttachmentDelivery.assessment_unavailable_message()
          }
        )

      {:error, :enoent} ->
        attachment_entry(
          message,
          label <> "unavailable: the stored attachment bytes could not be read.",
          nil,
          asset_id,
          "not-delivered",
          %{
            code: "attachment-unavailable",
            message: "The stored attachment bytes are unavailable."
          }
        )

      {:error, reason} ->
        Logger.warning("Attachment original file stat failed (#{reason})")

        attachment_entry(
          message,
          label <> "unavailable: the stored attachment bytes could not be read.",
          nil,
          asset_id,
          "unknown",
          %{
            code: "assessment-unavailable",
            message: AttachmentDelivery.assessment_unavailable_message()
          }
        )
    end
  end

  defp attachment_entry(message, label, block, asset_id, outcome, reason) do
    attempt =
      if is_binary(Map.get(message, :id)) and is_binary(Map.get(message, :client_message_id)) do
        %{
          message_id: message.id,
          session_key: message[:session_key],
          client_message_id: message.client_message_id,
          asset_id: asset_id,
          outcome: outcome,
          reason: reason
        }
      end

    %{label: label, block: block, attempt: attempt}
  end

  defp append_turn_attachment_labels(prompt, entries) do
    entries = Enum.map(entries, fn {label, image} -> {"#{label}", image} end)
    [{first_label, first_image} | remaining] = entries

    first_text =
      [prompt, first_label]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    blocks = [%{type: "text", text: first_text}]
    blocks = if first_image, do: blocks ++ [first_image], else: blocks

    blocks =
      Enum.reduce(remaining, blocks, fn {label, image}, acc ->
        acc = acc ++ [%{type: "text", text: label}]
        if image, do: acc ++ [image], else: acc
      end)

    if Enum.any?(blocks, &(&1.type == "image")) do
      blocks
    else
      Enum.map_join(blocks, "\n\n", & &1.text)
    end
  end

  defp assignment_identity_refresh_brief(turn, nil), do: turn

  defp assignment_identity_refresh_brief(turn, revision) do
    notice =
      "Tightbeam identity files were refreshed to revision #{revision} before this " <>
        "assignment brief. Re-read your Tightbeam skills before working."

    Map.update!(turn, :prompt, &(&1 <> "\n\n" <> notice))
  end

  defp refresh_assignment_identity_before_turn(config, db, session, turn) do
    if assignment_brief_turn?(db, turn) and
         not Tightbeam.Ephemeral.session?(db, session.session_key) and
         Org.current_pointer(db, session.session_key) do
      case Identity.with_live_revision_lock(config.base_dir, fn revision ->
             if session.identity_revision == revision do
               nil
             else
               harness = Harness.parse!(session.harness).id()
               snapshot = complete_session_snapshot(config, session, harness, revision)
               Placement.materialize_identity(config, session, snapshot)
               stamp_session_identity(db, session.session_key, snapshot)
               revision
             end
           end) do
        revision when is_binary(revision) ->
          revision

        nil ->
          nil

        failure ->
          Logger.error(
            "assignment identity refresh failed for #{session.session_key}; " <>
              "continuing at received revision: #{inspect(failure)}"
          )

          nil
      end
    end
  rescue
    error ->
      Logger.error(
        "assignment identity refresh failed for #{session.session_key}; " <>
          "continuing at received revision: #{Exception.message(error)}"
      )

      nil
  catch
    kind, reason ->
      Logger.error(
        "assignment identity refresh failed for #{session.session_key}; " <>
          "continuing at received revision: #{inspect({kind, reason})}"
      )

      nil
  end

  defp assignment_brief_turn?(db, turn) do
    case DB.query(
           db,
           """
           SELECT CASE WHEN t.assignmentId IS NOT NULL OR EXISTS (
             SELECT 1 FROM notice_batches b
             JOIN notice_batch_members m ON m.batchId=b.batchId AND m.state='included'
             JOIN wakes w ON w.wakeId=m.sourceWakeId
             WHERE b.deliveryWakeId=t.wakeId AND w.assignmentId IS NOT NULL
           ) THEN 1 ELSE 0 END
           FROM turns t WHERE t.seq=?1
           """,
           [turn.seq]
         ) do
      {:ok, [[1]]} -> true
      {:ok, [[0]]} -> false
      {:error, error} -> raise error
    end
  end

  defp turn_runner(config) do
    db = Map.get(config, :db, Tightbeam.DB)

    runner = fn turn ->
      session = Org.get(db, turn.session_key)
      # Path checks start before anything else so they have the most time to
      # return; the prompt below never waits for them.
      path_plan = Tightbeam.PathNotes.claimed(db, turn)
      echo = Projection.get(db, turn.message_id)

      outcome =
        with :ok <- stage(:checkout, admit_claimed_turn_route(db, session, turn)),
             {:ok, adapter, generation} <-
               stage(:checkout, checkout_adapter(session, config, turn)),
             {:ok,
              %{
                generation: prompt_generation,
                session: active_session,
                identity_refresh_revision: identity_refresh_revision
              } = runtime} <-
               stage(
                 :session,
                 with_session_mutation_lock(turn.session_key, fn ->
                   # Tune holds this same lock across adapter apply and record
                   # commit. Re-read inside it so the push cannot use the
                   # pre-checkout snapshot or interleave with that sequence.
                   current = Org.get(db, turn.session_key)

                   identity_refresh_revision =
                     refresh_assignment_identity_before_turn(config, db, current, turn)

                   current = Org.get(db, turn.session_key)

                   case configured_turn_session(
                          config,
                          db,
                          adapter,
                          generation,
                          %{
                            session
                            | model: current.model,
                              identity_revision: current.identity_revision,
                              identity_render_contract: current.identity_render_contract,
                              identity_guidance_digest: current.identity_guidance_digest
                          },
                          turn
                        ) do
                     {:ok, selected} ->
                       {:ok,
                        Map.put(selected, :identity_refresh_revision, identity_refresh_revision)}

                     error ->
                       error
                   end
                 end)
               ),
             {:ok, prepared_prompt} <-
               stage(
                 :context,
                 prepare_turn_with_switch_context(
                   db,
                   turn,
                   active_session,
                   identity_refresh_revision,
                   config
                 )
               ),
             {:ok, result} <-
               stage_with_session(
                 :prompt,
                 prompt_turn(
                   config,
                   db,
                   turn,
                   runtime,
                   prepared_prompt,
                   path_plan,
                   fn request_id, event_key ->
                     result =
                       DB.owed_work(fn ->
                         Tightbeam.TurnLifecycle.append(db, turn.seq, %{
                           event_key: event_key,
                           producer_event_id:
                             "acp:#{turn.owner_lease}:request:#{request_id}:prompt-dispatched",
                           kind: "prompt_dispatched",
                           stage: "prompt",
                           outcome: "dispatched",
                           cause: "acp:port-write",
                           principal: "process:tightbeam",
                           owner_lease: turn.owner_lease,
                           adapter_gen: prompt_generation,
                           acp_request_id: request_id,
                           detail: %{v: 1, harklight_receipt_agent: active_session.display_name}
                         })
                       end)

                     if result in [:ok, :duplicate],
                       do: Tightbeam.HarklightReceipts.dispatched(turn.seq)

                     result
                   end
                 ),
                 active_session
               ) do
          attention_tier = elected_attention(db, turn.seq)
          refused? = match?(%{work_outcome: :did_not_perform}, result)

          # The lane's terminal CAS owns success publication. Recovery can
          # terminalize this turn while its adapter result is in flight; a
          # losing runner must not append assistant messages before that CAS.
          record_in_txn = fn txn ->
            append_assistant_messages_in_txn(txn, turn, echo, result, attention_tier)

            Tightbeam.Ephemeral.final_message_in_txn(
              txn,
              turn.session_key,
              List.last(assistant_message_texts(result))
            )

            health_publication =
              unless refused? do
                DB.Txn.side_record(txn, "harness recovery", fn ->
                  HarnessHealth.resolve_normal_turn_in_txn(txn, active_session, turn,
                    provider_accounts_enabled: Map.get(config, :provider_accounts_enabled, false)
                  )
                end)
              end

            fn ->
              if is_function(health_publication, 0), do: health_publication.()
            end
          end

          if refused? do
            reason = "The provider refused the prompt."

            failure_publish = fn _terminal ->
              append_turn_failed_marker(db, turn.session_key, reason)
            end

            {:error,
             %{
               work_outcome: :did_not_perform,
               reason: reason,
               terminal_publish: failure_publish,
               record_in_txn: record_in_txn
             }}
          else
            {:ok,
             %{
               terminal_publish: fn _terminal -> :ok end,
               record_in_txn: record_in_txn
             }}
          end
        else
          {:error, failure} ->
            {failed_stage, reason, active_session, partial_reply} =
              turn_failure_context(failure, session)

            attention_tier = elected_attention(db, turn.seq)

            # A FAILED TURN FAILS. It does not freeze the session behind a
            # ruling. Adjudication — episodes, holds, an escalation ladder, a
            # `tightbeam adjudicate` verb — was deleted 2026-08-05 (the operator: "why
            # is the substrate making a model selection?"), because model choice
            # is judgment and judgment belongs to inference, not to a substrate
            # mechanism. The pattern spec said exactly that in its first
            # paragraph and the implementation contradicted it anyway.
            #
            # The substrate owes three things here and owes nothing else: the
            # truth (a `failed` turn row), the named reason (`turns.error` and
            # the `[turn failed]` marker in chat), and the record (the lifecycle
            # event). An agent reading model-policy guidance decides what to do
            # about it — retry elsewhere, spawn something else, or refuse.
            #
            # What this replaced was not merely excess: the hold healed into
            # itself. Clearing it resumed the turn, the turn re-hit the same
            # condition, and it re-raised — a production gateway livelocked a session
            # behind a ruling whose only documented exit, `tightbeam adjudicate`,
            # was parsed in args.rs and never routed in dispatch.rs.
            # The refusal replaces the SENTENCE, never the evidence. `reason` is
            # what the user reads; `raw_reason` and `failed_stage` are what the
            # record keeps, because the sentence is a flattening and the next
            # misclassification will be diagnosed from what it flattened.
            # `raw_reason` is the classification every decision below always
            # read; `diagnostic` is the original failure the adapter carried.
            diagnostic = ErrorDiagnostic.of(reason)
            classified_reason = ErrorDiagnostic.classified(reason)
            raw_reason = model_selection_record_reason(classified_reason)

            prewrite_evidence =
              Tightbeam.NoticeSubmission.prewrite_evidence(failed_stage, raw_reason)

            typed_account_auth? =
              Map.get(config, :provider_accounts_enabled, false) and
                is_binary(turn[:account_id]) and
                HarnessHealth.typed_account_auth_rejection?(raw_reason)

            confirmed_account_auth? =
              typed_account_auth? and failed_stage in [:checkout, :session] and
                Tightbeam.Credentials.confirm_claimed_account_rejection?(config, turn)

            reason = turn_failure_reason(reason, classified_reason, active_session)

            role_model_choices =
              role_model_choices_for_failure(
                db,
                session,
                turn,
                failed_stage,
                raw_reason,
                diagnostic
              )

            failure_publish = fn _terminal ->
              # THE ERROR MUST REACH THE CHAT. Every failed turn gets the marker
              # now; the adjudication path used to skip it because the brief was
              # its message, and a failure that lost its brief showed the operator
              # "agent progress interrupted" with no reason attached.
              append_turn_failed_marker(db, turn.session_key, error_sentence(reason))
            end

            # The RECORD half of the substrate's obligation. `Ledger.finish_in_txn`
            # writes the failed row and the sentence the user saw; this keeps
            # what that sentence flattened — WHICH STAGE died and the underlying
            # term — in the same transaction, so the record and the terminal
            # state cannot disagree. It runs only when the finish WON, which is
            # what stops a double-finish from double-recording.
            #
            # The stage is the load-bearing half. The first production
            # touch was misdiagnosed three times because "the turn failed" was
            # all the durable evidence there was: a checkout fault, a mid-engine
            # fault and a prompt-dispatch fault all read identically after the
            # fact.
            record_in_txn = fn txn ->
              if partial_reply do
                append_assistant_messages_in_txn(
                  txn,
                  turn,
                  echo,
                  partial_reply,
                  attention_tier
                )
              end

              detail =
                try do
                  JSON.encode!(
                    ErrorDiagnostic.put(%{stage: failed_stage, reason: raw_reason}, diagnostic)
                  )
                rescue
                  exception ->
                    Logger.warning(
                      "turn failure detail fell back to inspected terms (#{ErrorDiagnostic.log_summary(:error, exception)})"
                    )

                    JSON.encode!(
                      ErrorDiagnostic.put(
                        %{stage: inspect(failed_stage), term: inspect(raw_reason)},
                        diagnostic
                      )
                    )
                end

              EventLog.lifecycle_in_txn(txn, "harness_turn_error", turn.session_key, detail)

              if is_list(role_model_choices) do
                EventLog.lifecycle_in_txn(
                  txn,
                  "role_model_choice_refusal",
                  turn.session_key,
                  JSON.encode!(%{turnSeq: turn.seq, choices: role_model_choices})
                )
              end

              if prewrite_evidence do
                Tightbeam.NoticeSubmission.restore_in_txn(txn, turn, prewrite_evidence)
              end

              assessment =
                HarnessHealth.assess_turn_failure_in_txn(
                  txn,
                  active_session,
                  turn,
                  failed_stage,
                  ErrorDiagnostic.diagnosed(raw_reason, diagnostic)
                )

              Tightbeam.Wakes.preserve_failed_intent_for_terminal_in_txn(
                txn,
                turn.seq,
                assessment
              )

              HarnessHealth.record_turn_failure_in_txn(
                txn,
                active_session,
                turn,
                failed_stage,
                assessment,
                confirmed_account_auth: confirmed_account_auth?,
                provider_accounts_enabled: Map.get(config, :provider_accounts_enabled, false)
              )
            end

            {:error,
             %{
               reason: reason,
               terminal:
                 if(
                   match?({:lifecycle_trace_failed_after_prompt, _, _}, raw_reason) or
                     match?({:interrupted_outcome_unknown, _}, raw_reason),
                   do: "failed_unknown",
                   else: "failed"
                 ),
               terminal_publish: failure_publish,
               record_in_txn: record_in_txn,
               record_required: not is_nil(partial_reply),
               prewrite_evidence: prewrite_evidence
             }}
        end

      outcome
    end

    fn turn ->
      session = Org.get(db, turn.session_key)
      Placement.with_turn_directory(config, session, fn -> runner.(turn) end)
    end
  end

  # The adapter groups chunks by ACP's public messageId. Commit the whole set
  # before publishing any row so a crash cannot expose half of one turn's
  # assistant messages. Legacy adapters and test doubles return only `text`;
  # they keep the historical one-row behavior through the fallback below.
  defp append_assistant_messages_in_txn(txn, turn, echo, result, attention_tier) do
    Enum.map(assistant_message_rows(result), fn %{text: text, logical_message_id: id} ->
      {:appended, reply} =
        Projection.append_in_txn(txn, %{
          id: id,
          session_key: turn.session_key,
          role: "assistant",
          content: text,
          sender: "tightbeam",
          reply_to_message_id: echo && echo.id,
          reply_to_client_message_id: echo && echo.client_message_id,
          attention_tier: attention_tier
        })

      DB.Txn.side_record(txn, "answer notice", fn ->
        Tightbeam.Firehose.Publisher.message_in_txn(txn, turn.session_key, reply)
      end)

      reply
    end)
  end

  defp assistant_message_rows(%{messages: messages}) when is_list(messages) and messages != [] do
    Enum.map(messages, fn message ->
      %{
        text: Map.fetch!(message, :text),
        logical_message_id: Map.get(message, :logical_message_id)
      }
    end)
  end

  defp assistant_message_rows(%{text: text}) when is_binary(text),
    do: [%{text: text, logical_message_id: nil}]

  defp assistant_message_texts(%{messages: messages}) when is_list(messages) and messages != [] do
    Enum.map(messages, &Map.fetch!(&1, :text))
  end

  defp assistant_message_texts(%{text: text}) when is_binary(text), do: [text]

  defp stage(stage, {:error, reason}), do: {:error, {stage, reason}}
  defp stage(_stage, result), do: result

  defp stage_with_session(stage_name, result, session) do
    case stage(stage_name, result) do
      {:error, {^stage_name, reason}} -> {:error, {stage_name, reason, session}}
      other -> other
    end
  end

  defp turn_failure_context(
         {:prompt, {:prompt_incomplete, reason, reply}, session},
         _fallback
       ),
       do: {:prompt, reason, session, reply}

  defp turn_failure_context({failed_stage, reason, session}, _fallback),
    do: {failed_stage, reason, session, nil}

  defp turn_failure_context({failed_stage, reason}, fallback),
    do: {failed_stage, reason, fallback, nil}

  @doc false
  def adapter_key(%{harness: harness} = session, slot \\ "shared") do
    Harness.session_slot_adapter_key(Harness.parse!(harness), session, slot)
  end

  defp route_adapter_key(session, route), do: adapter_key(session, route_slot(route))

  defp route_slot(route), do: Map.get(route, :account_slot, "shared")

  # A sandboxed session's account is parked under the adapter it runs under.
  defp fence_key({_harness, identity, _host} = key) do
    if Tightbeam.Sandbox.parse_identity(identity),
      do: Placement.placement_adapter_key(key),
      else: key
  end

  defp adapter_for_route(coordinator, session, route, turn?) do
    fetch = fn key ->
      if turn?,
        do: AdapterCoordinator.adapter_for_turn(coordinator, key),
        else: AdapterCoordinator.adapter_for(coordinator, key)
    end

    key = route_adapter_key(session, route)

    # A session's own worker starts only once the adapter it runs under is ready.
    if match?({:session, _}, Harness.adapter_key_scope(key)) do
      with {:ok, _parent, _parent_generation} <- fetch.(Placement.placement_adapter_key(key)) do
        fetch.(key)
      end
    else
      fetch.(key)
    end
  end

  # The in-chat failure marker for terminals that lost their runner closure:
  # turns recovered at boot (failed_unknown), task crashes, republished rows.
  @doc false
  # Test seam: the terminal publisher is otherwise only reachable through
  # children/1's wiring, and the crash-recovery marker is exactly the path
  # that has no runner closure to drive it from a test.
  def terminal_publisher_for_test(db), do: terminal_publisher(db)

  defp terminal_publisher(db) do
    fn %{session_key: session_key, status: status} = row ->
      # Crash-recovered failures get the in-chat marker too — this path IS
      # the "interrupted: outcome unknown" case, the one most likely to
      # otherwise read as a swallowed prompt. Exactly-once: callers invoke
      # this only on the ledger's CAS transition / unpublished-terminal scan.
      if status not in ["delivered", "canceled"] do
        error =
          row
          |> Map.get(:error)
          |> decode_public_error()
          |> Kernel.||("interrupted: outcome unknown")

        append_turn_failed_marker(db, session_key, error, status == "failed_unknown")
      end

      :ok
    end
  end

  @doc false
  def identity_staleness_alarm_for_test(db, now),
    do: identity_staleness_alarm(db, now)

  defp emit_identity_staleness_alarm(db) do
    best_effort(fn -> identity_staleness_alarm(db, System.system_time(:millisecond)) end)
  end

  # Publication and the slow scheduler tick are the only callers. Counts run
  # exclusively on readers; the writer only confirms revision and notice ID.
  defp identity_staleness_alarm(db, now) do
    case DB.read_transaction(db, &identity_staleness_check_in_txn(&1, now)) do
      {:ok, {:late, _, _, _, _, _} = late} ->
        case DB.transaction(db, &identity_staleness_alarm_in_txn(&1, now, late)) do
          {:ok, result} -> result
          {:error, error} -> raise error
        end

      {:ok, result} ->
        result

      {:error, error} ->
        raise error
    end
  end

  defp identity_staleness_alarm_in_txn(
         txn,
         now,
         {:late, revision, late_count, wake_id, owner, target}
       ) do
    case identity_staleness_notice_in_txn(txn, now) do
      {:pending, ^revision, _published_at, ^wake_id} ->
        Wakes.schedule_in_txn(txn, %{
          wake_id: wake_id,
          session_key: target,
          owner_user_id: owner,
          origin: "process:tightbeam",
          prompt:
            Tightbeam.Reminders.render(txn, "identity-staleness", %{
              late_count: late_count,
              revision: revision
            }),
          due_at: now,
          target_gate: 0
        })

        {:scheduled, late_count, revision}

      {:pending, _, _, _} ->
        :revision_changed

      result ->
        result
    end
  end

  # Reads only. The day's notice is looked up before anything is counted, so
  # once it exists a tick costs two key lookups and no count. The live
  # revision is read out of the served projection in SQL: the item carries
  # per-session data, and decoding all of it to read one field grew with the
  # number of sessions.
  defp identity_staleness_check_in_txn(txn, now) do
    case identity_staleness_notice_in_txn(txn, now) do
      {:pending, revision, published_at, wake_id} ->
        with late_count when late_count > 0 <-
               identity_staleness_late_count(txn, revision, published_at),
             {owner, target} <- identity_staleness_owner(txn) do
          {:late, revision, late_count, wake_id, owner, target}
        else
          0 -> :current
          nil -> :no_owner_surface
        end

      result ->
        result
    end
  end

  defp identity_staleness_notice_in_txn(txn, now) do
    case Txn.q(
           txn,
           "SELECT json_extract(item, '$.liveRevision'), updatedAt " <>
             "FROM admin_projection_versions " <>
             "WHERE resource = 'identity' AND primaryKey = 'served'",
           []
         ) do
      [[revision, published_at]] when is_binary(revision) ->
        wake_id = identity_staleness_wake_id(revision, now)

        case Txn.q(txn, "SELECT 1 FROM wakes WHERE wakeId = ?1", [wake_id]) do
          [[1]] ->
            :already_notified

          [] ->
            {:pending, revision, published_at, wake_id}
        end

      [[revision, _published_at]] ->
        raise "identity/served projection has no live revision: #{inspect(revision)}"

      [] ->
        :no_published_identity
    end
  end

  defp identity_staleness_wake_id(revision, now) do
    epoch_day = div(now, 86_400_000)
    digest = :crypto.hash(:sha256, "identity-staleness:#{revision}:#{epoch_day}")
    "w_" <> Base.encode16(digest, case: :lower)
  end

  # A session's turns start in `seq` order, so its newest started turn alone
  # decides whether it ran after the publication: one index step per session.
  # Asking instead whether ANY turn started after the publication reads every
  # turn row of every session that is behind, which on a large org held the
  # writer for seconds per turn end from the moment a revision was published.
  defp identity_staleness_late_count(txn, revision, published_at) do
    [[late_count]] =
      Txn.q(
        txn,
        """
        SELECT COUNT(*)
        FROM sessions AS session
        WHERE session.state = 'active'
          AND session.identityRevision IS NOT ?1
          AND (
            SELECT turn.startedAt FROM turns AS turn
            WHERE turn.sessionKey = session.sessionKey
              AND turn.startedAt IS NOT NULL
            ORDER BY turn.seq DESC
            LIMIT 1
          ) >= ?2
        """,
        [revision, published_at]
      )

    late_count
  end

  defp identity_staleness_owner(txn) do
    txn
    |> Txn.q("SELECT userId FROM users WHERE isAdmin = 1 ORDER BY createdAt, userId", [])
    |> Enum.find_value(fn [owner] ->
      target = Org.personal_session_key(owner)

      case Txn.q(
             txn,
             "SELECT 1 FROM sessions WHERE sessionKey = ?1 AND ownerUserId = ?2 " <>
               "AND state = 'active'",
             [target, owner]
           ) do
        [[1]] -> {owner, target}
        [] -> nil
      end
    end)
  end

  # Adapter checkout with a HUMAN-readable failure: :degraded is an atom
  # for machines; the chat bubble names the host.
  # Real cancel (gateway.ts cancelCurrent parity, upgraded): the lane owns
  # the CAS-then-kill; here we best-effort tell the harness to stop
  # generating (ACP session/cancel notification —
  # fire-and-forget; the substrate's truth is the ledger row either way).
  defp clear_stranded_result(config, _db, call) do
    p = call.params

    with {:ok, seq} <- clear_seq(p[:turn_seq]),
         {:ok, reason} <- clear_reason(p[:reason]),
         {:ok, idempotency_key} <- clear_idempotency_key(p[:idempotency_key]),
         :ok <-
           Tightbeam.LaneManager.ensure_lane_quiet(
             Map.get(config, :lane_manager, Tightbeam.LaneManager),
             call.session_key
           ) do
      case Tightbeam.SessionLane.clear_stranded(
             call.session_key,
             seq,
             reason,
             idempotency_key,
             call.origin
           ) do
        {:ok, %{seq: clear_seq, replayed: replayed}} ->
          %{ok: true, turn_seq: clear_seq, replayed: replayed}

        {:ok, %{replayed: replayed}} ->
          %{ok: true, turn_seq: seq, replayed: replayed}

        {:error, error} ->
          error

        :no_lane ->
          %{code: "lane_unavailable", message: "session lane is unavailable"}
      end
    else
      {:error, code, message} -> %{code: code, message: message}
    end
  end

  defp clear_seq(seq) when is_integer(seq) and seq > 0, do: {:ok, seq}
  defp clear_seq(_), do: {:error, "invalid_turn_seq", "turnSeq must be a positive integer"}

  defp clear_reason(reason) when is_binary(reason) and byte_size(reason) in 1..512,
    do: {:ok, reason}

  defp clear_reason(_), do: {:error, "invalid_reason", "reason must be 1-512 bytes"}

  defp clear_idempotency_key(key) when is_binary(key) and byte_size(key) in 1..200,
    do: {:ok, key}

  defp clear_idempotency_key(_),
    do: {:error, "invalid_idempotency_key", "idempotencyKey must be 1-200 bytes"}

  defp cancel_result(db, call) do
    case Tightbeam.SessionLane.cancel_current(call.session_key) do
      {:ok, %{seq: seq}} ->
        leg =
          with %{} = session <- Org.get(db, call.session_key) do
            harness_cancel(db, session)
          end

        Ledger.mark_published(db, seq)
        # The lane cancel succeeded, so the result stays ok; the harness leg's
        # truth rides in the diagnostic.
        ErrorDiagnostic.put(%{ok: true}, cancel_leg(leg))

      {:error, %DB.Overloaded{}} ->
        %{ok: false, code: "busy", message: "database overloaded; retry later"}

      _ ->
        %{ok: false, code: "not_running", message: "no turn in flight"}
    end
  end

  # Steer Current Turn. The steered message joins the running turn `turnSeq`
  # through the adapter running it; nothing is queued, stopped or sent as a new
  # prompt. The request is reserved under its client identity before dispatch,
  # so a retry with the same device and client message ID never reaches the
  # harness again (see `Tightbeam.SteeredMessages`).
  defp steer_result(config, db, call) do
    p = call.params
    session_key = p[:session_key] || call.session_key

    with {:ok, request} <- steer_request(db, config, call, p),
         {:ok, session} <- steer_session(db, call, session_key) do
      request =
        Map.merge(request, %{
          id: "s_" <> Tightbeam.Id.uuid4(),
          session_key: session.session_key,
          sender: call.origin
        })

      :global.trans({{__MODULE__, :steer, session.session_key}, self()}, fn ->
        case SteeredMessages.existing(db, request) do
          nil -> steer_running_turn(config, db, call, session, request)
          prior -> steer_retry(db, prior, request)
        end
      end)
    end
  end

  # The same reach as the session-control route: the session's owner or an
  # admin. Anything else reads as an unknown session.
  defp steer_session(db, call, session_key) do
    session = is_binary(session_key) && Org.get(db, session_key)
    caller = principal_caller(db, call)

    if session && caller &&
         (caller.owner_user_id == session.owner_user_id or admin_caller?(db, call)),
       do: {:ok, session},
       else: %{ok: false, code: "not_found", message: "unknown session"}
  end

  # The message carries the same content, attachment references and submitter
  # as an ordinary post, checked the same way.
  defp steer_request(db, config, call, p) do
    with true <- is_integer(p[:turn_seq]) and p[:turn_seq] > 0,
         {:ok, attachments} <- canonical_post_attachments(Map.get(p, :attachments)),
         :ok <- steer_has_message(p[:content], attachments),
         {:ok, submitter} <- canonical_submitter(Map.get(p, :submitter)),
         :ok <- validate_post_attachments(db, config, call, attachments) do
      {:ok,
       %{
         turn_seq: p[:turn_seq],
         content: p[:content] || "",
         attachments: attachments,
         submitter: steer_submitter(db, call, submitter),
         # `tightbeam steer` may leave the message identity to the gateway; each
         # such call is then a new message.
         device_id: p[:device_id] || "tightbeam-cli",
         client_message_id: p[:client_message_id] || "c_" <> Tightbeam.Id.uuid4()
       }}
    else
      false ->
        %{ok: false, code: "invalid_message", message: "turnSeq must be a positive integer"}

      :error ->
        %{
          ok: false,
          code: "invalid_message",
          message: "attachments must be canonical attachment references"
        }

      {:error, :submitter} ->
        %{
          ok: false,
          code: "invalid_message",
          message: "submitter must contain nullable identity and displayName strings"
        }

      {:error, :empty} ->
        %{
          ok: false,
          code: "invalid_message",
          message: "a steered message needs content or attachments"
        }

      {:error, :invalid_asset} ->
        %{ok: false, code: "invalid_message", message: "attachment asset is unavailable"}

      {:over_limit, offending_asset_ids} ->
        %{
          ok: false,
          code: "attachment_over_limit",
          message: "This file exceeds the delivery limit.",
          max_deliverable_attachment_bytes: AttachmentDelivery.max_deliverable_bytes(),
          offending_asset_ids: offending_asset_ids
        }
    end
  end

  # The same rule as the session-control route: content, attachments or both.
  defp steer_has_message(content, attachments)
       when is_binary(content) and (content != "" or attachments != []),
       do: :ok

  defp steer_has_message(nil, [_ | _]), do: :ok

  defp steer_has_message(_content, _attachments),
    do: {:error, :empty}

  defp steer_submitter(db, %{origin: "user:" <> _} = call, submitter),
    do: post_submitter(db, call, submitter)

  defp steer_submitter(_db, _call, submitter), do: submitter

  defp steer_running_turn(config, db, call, session, request) do
    with :ok <- steer_turn_running(db, session.session_key, request.turn_seq),
         %{harness_session_id: sid} <-
           Org.current_pointer(db, session.session_key) || steer_refusal(:turn_not_current),
         {:ok, adapter, _generation} <- steer_adapter(resident_adapter(db, session)),
         :ok <- steer_protocol(adapter, request) do
      prepared = steer_content(config, db, call, session, request, request.id)

      case SteeredMessages.reserve(db, request) do
        :reserved -> steer_dispatch(db, adapter, sid, request, prepared)
        :taken -> steer_refusal(:client_message_conflict)
        {:existing, prior} -> steer_retry(db, prior, request)
      end
    end
  end

  defp steer_dispatch(db, adapter, sid, request, prepared) do
    case Adapter.steer(adapter, sid, request.turn_seq, prepared.content) do
      {:ok, :injected} ->
        with %{ok: true} = receipt <- steer_accepted(db, request, false) do
          persist_attachment_attempts(db, prepared.attempts, :accepted)
          receipt
        end

      # The adapter may have delivered it: keep the reservation.
      {:error, {:steer_unconfirmed, _detail} = reason} ->
        steer_refusal(reason)

      # Definitely not delivered: the identity is free for another try.
      {:error, reason} ->
        :ok = SteeredMessages.release(db, request)
        steer_refusal(reason)
    end
  end

  # The harness has the message. A record that fails here is written by the
  # next retry with the same identity; until then the client is told only that
  # the message may have arrived.
  defp steer_accepted(db, request, replayed) do
    if not replayed, do: :ok = SteeredMessages.mark_injected(db, request)
    {:ok, message_id} = record_steered_message(db, request)
    steer_receipt(message_id, request, replayed)
  rescue
    error ->
      Logger.error("steered message is not recorded yet: #{inspect(error.__struct__)}")
      steer_refusal({:steer_unconfirmed, :delivered_not_recorded})
  end

  # The injected message enters the transcript under its reserved ID, its
  # request is marked recorded and its message.created notice is queued, all in
  # one transaction.
  defp record_steered_message(db, %{session_key: session_key} = request) do
    DB.transaction(db, fn txn ->
      {:appended, message} =
        Projection.append_in_txn(txn, %{
          id: request.id,
          session_key: session_key,
          role: "user",
          content: request.content,
          attachments: request.attachments,
          sender: request.sender,
          submitter: request[:submitter],
          device_id: request.device_id,
          client_message_id: request.client_message_id
        })

      :ok = SteeredMessages.mark_recorded_in_txn(txn, request, message.id)
      :ok = Tightbeam.Firehose.Publisher.message_in_txn(txn, session_key, message)
      message.id
    end)
  end

  # Attachments ride only where the running adapter carries the full message.
  defp steer_protocol(adapter, request) do
    case Adapter.steering(adapter) do
      {:supported, protocol} ->
        if request.attachments == [] or protocol.attachments_supported?(),
          do: :ok,
          else: steer_refusal(:attachments_unsupported)

      {:unsupported, reason} ->
        steer_refusal({:steer_unsupported, reason})

      {:error, :steering_not_negotiated} ->
        steer_refusal({:steer_unsupported, "the running adapter has not negotiated steering"})

      {:error, reason} ->
        steer_refusal({:steer_unconfirmed, reason})
    end
  end

  # The same prompt an ordinary post becomes: the sender line, then each
  # attachment's label with its inline image or staged original file.
  defp steer_content(config, db, call, session, request, message_id) do
    text =
      case call.origin do
        "user:" <> _ -> decorate_human_prompt(request.content, request.submitter)
        origin -> decorate_delivery_prompt(request.content, origin)
      end

    message = %{
      id: message_id,
      seq: "steered",
      session_key: session.session_key,
      client_message_id: request.client_message_id
    }

    prepared =
      request.attachments
      |> Enum.with_index(1)
      |> Enum.map(fn {attachment, index} ->
        prepare_turn_attachment(db, config, session, message, attachment, index)
      end)

    entries = Enum.map(prepared, &{&1.label, &1.block})

    %{
      content: if(entries == [], do: text, else: append_turn_attachment_labels(text, entries)),
      attempts: prepared |> Enum.map(& &1.attempt) |> Enum.reject(&is_nil/1)
    }
  end

  defp steer_receipt(message_id, request, replayed) do
    %{
      ok: true,
      turn_seq: request.turn_seq,
      message_id: message_id,
      device_id: request.device_id,
      client_message_id: request.client_message_id
    }
    |> then(&if(replayed, do: Map.put(&1, :replayed, true), else: &1))
  end

  defp steer_turn_running(db, session_key, turn_seq) do
    case DB.query(
           db,
           "SELECT 1 FROM turns WHERE seq = ?1 AND sessionKey = ?2 AND status = 'running'",
           [turn_seq, session_key]
         ) do
      {:ok, [[1]]} -> :ok
      {:ok, []} -> steer_refusal(:turn_not_current)
      {:error, error} -> raise error
    end
  end

  defp steer_adapter({:ok, _adapter, _generation} = resident), do: resident
  defp steer_adapter(_unavailable), do: steer_refusal(:turn_not_current)

  # A retry of the same request answers from its reservation and never reaches
  # the harness; any other reuse of the identity is refused.
  defp steer_retry(db, prior, request) do
    request = %{request | id: prior.message_id}

    cond do
      not SteeredMessages.same_request?(prior, request) ->
        steer_refusal(:client_message_conflict)

      prior.state == "recorded" ->
        steer_receipt(prior.message_id, request, true)

      prior.state == "injected" ->
        steer_accepted(db, request, true)

      true ->
        steer_refusal({:steer_unconfirmed, :earlier_request_unresolved})
    end
  end

  defp steer_refusal(:turn_not_current),
    do: %{
      ok: false,
      code: "steer_turn_ended",
      message: "that turn is not running; nothing was delivered"
    }

  defp steer_refusal(:attachments_unsupported),
    do: %{
      ok: false,
      code: "steer_attachments_unsupported",
      message: "the running adapter cannot steer a message with attachments; nothing was sent"
    }

  defp steer_refusal(:client_message_conflict),
    do: %{
      ok: false,
      code: "client_message_conflict",
      message: "this clientMessageId already names a different message"
    }

  defp steer_refusal({:steer_unsupported, reason}),
    do: %{ok: false, code: "steer_unsupported", message: reason}

  defp steer_refusal({:steer_failed, detail}) do
    %{
      ok: false,
      code: "steer_rejected",
      message: "the running harness refused the message; nothing was delivered"
    }
    |> ErrorDiagnostic.put(
      ErrorDiagnostic.new("steer_rejected", origin: "acp_steering", reason: detail)
    )
  end

  defp steer_refusal({:steer_unconfirmed, detail}) do
    %{
      ok: false,
      code: "steer_delivery_uncertain",
      message:
        "the message was sent but the harness gave no definite answer; it may have been delivered"
    }
    |> ErrorDiagnostic.put(
      ErrorDiagnostic.new("steer_delivery_uncertain", origin: "acp_steering", reason: detail)
    )
  end

  # The durable receipt describes the present recovery action, not a claim
  # reconstructed across the historical lifecycle epoch.
  defp resume_claim_result(db, call) do
    key = call.params[:session_key]
    seq = call.params[:turn_seq]

    with true <- is_binary(key) and key != "" and is_integer(seq) and seq > 0,
         :ok <- repair_authorized(db, call, nil),
         {:ok, receipt} <- Ledger.claim_resume_receipt(db, key, seq) do
      case receipt do
        [_] ->
          resume_claim_receipt_result(key, seq, receipt, true)

        [] ->
          case Ledger.claim_hold(db, key) do
            %{seq: ^seq, assignmentId: nil, readable: true} ->
              with :ok <- LaneManager.ensure_lane_quiet(key) do
                # Whether the lane acknowledged or reconciled the claim, read
                # the same durable disposition used by a subsequent replay.
                Tightbeam.SessionLane.retry_claim(key, nil, seq, call.principal)

                case Ledger.claim_resume_receipt(db, key, seq) do
                  {:ok, [_] = recorded} ->
                    resume_claim_receipt_result(key, seq, recorded, false)

                  {:ok, []} ->
                    %{
                      ok: false,
                      code: "claim_not_resumed",
                      message:
                        "exact head remains unresolved; inspect session-diagnose before retry"
                    }

                  {:error, reason} ->
                    %{ok: false, code: "claim_read_failed", message: inspect(reason)}
                end
              else
                _ ->
                  %{ok: false, code: "claim_not_resumed", message: "session lane is unavailable"}
              end

            _ ->
              resume_claim_mismatch()
          end
      end
    else
      {:error, code, message} ->
        %{ok: false, code: code, message: message}

      {:error, reason} ->
        %{ok: false, code: "claim_read_failed", message: inspect(reason)}

      _ ->
        %{
          ok: false,
          code: "invalid_request",
          message: "resume-claim requires exact sessionKey and positive turnSeq"
        }
    end
  end

  defp resume_claim_receipt_result(key, seq, [[status, _error, principal]], replay) do
    common = %{
      sessionKey: key,
      turnSeq: seq,
      action: "resume",
      alreadyResumed: replay,
      principal: principal,
      turnStatus: status
    }

    if status in ["queued", "failed_unknown"] do
      Map.merge(common, %{
        ok: false,
        code: "claim_outcome_unknown",
        disposition: "reconciliation_required",
        message:
          "recovery receipt exists but the turn requires reconciliation; no new claim was attempted"
      })
    else
      Map.merge(common, %{ok: true, disposition: "claim_committed"})
    end
  end

  defp resume_claim_mismatch,
    do: %{
      ok: false,
      code: "claim_resume_mismatch",
      message: "expected readable unassigned held head; assigned heads use repair-assignment"
    }

  defp settle_turn_result(db, call) do
    with true <- admin_caller?(db, call),
         {:ok, request} <- StaleTurnSettlement.request(call.params, call.principal) do
      case StaleTurnSettlement.replay_precheck(db, request) do
        {:ok, result} ->
          public_settlement_result(result)

        {:error, refusal} ->
          refusal

        :continue ->
          case Org.get(db, request.session_key) do
            nil ->
              %{code: "session_not_found", message: "session not found"}

            %{state: state} when state != "active" ->
              %{code: "session_retired", message: "session is not active"}

            _active ->
              case LaneManager.ensure_settlement_lane(
                     Tightbeam.LaneManager,
                     request.session_key
                   ) do
                {:ok, lane_pid, reservation_token} ->
                  case Tightbeam.SessionLane.settle_stale(
                         lane_pid,
                         reservation_token,
                         request
                       ) do
                    {:ok, result} -> public_settlement_result(result)
                    {:error, refusal} -> refusal
                  end

                {:error, reason} ->
                  Logger.warning(
                    "stale turn settlement lane unavailable (#{ErrorDiagnostic.log_summary(:error, reason)})"
                  )

                  %{code: "turn_status_ambiguous", message: "turn liveness is ambiguous"}
              end
          end
      end
    else
      {:error, refusal} -> refusal
      _ -> %{code: "not_authorized", message: "administrator required"}
    end
  end

  defp public_settlement_result(result),
    do: Map.drop(result, [:message_id, :stored_error])

  # The turn is already canceled in its lane; this leg only asks the harness to
  # stop too. `session/cancel` is an ACP notification, so even a delivered one is
  # never acknowledged: the best outcome is "unconfirmed", never "verified".
  defp harness_cancel(db, session) do
    with {:pointer, %{harness_session_id: sid}} <-
           {:pointer, Org.current_pointer(db, session.session_key)},
         {:ok, adapter, _gen} <-
           adapter_for_route(
             Tightbeam.AdapterCoordinator,
             session,
             resident_route(db, session),
             false
           ) do
      Tightbeam.Acp.Conn.notify(Tightbeam.Acp.Adapter.conn(adapter), "session/cancel", %{
        sessionId: sid
      })

      {:unconfirmed, sid}
    else
      {:pointer, _} -> {:not_sent, :no_pointer}
      {:error, reason} -> {:failed, ErrorDiagnostic.with_facts(reason, [])}
    end
  rescue
    exception -> {:failed, ErrorDiagnostic.exception(exception, __STACKTRACE__)}
  catch
    kind, reason -> {:failed, ErrorDiagnostic.caught(kind, reason, __STACKTRACE__, [])}
  end

  defp cancel_leg({:unconfirmed, sid}),
    do: cancel_node("unconfirmed", status: "unconfirmed", sent: true, session_id: sid)

  defp cancel_leg({:not_sent, why}),
    do: cancel_node("unknown", status: "not_sent", sent: false, precondition: why)

  defp cancel_leg({:failed, cause}),
    do: cancel_node("unknown", status: "failed", sent: false, cause: cause)

  # No session row: nothing was attempted, so there is no leg to report.
  defp cancel_leg(_), do: nil

  defp cancel_node(kind, facts) do
    ErrorDiagnostic.new(
      kind,
      [operation: "session/cancel", phase: "harness_cancel", origin: "gateway"] ++ facts
    )
  end

  # The coordinator names why the circuit opened; the refusal carries its count and
  # the last failure's redacted evidence so a caller need not read /version to learn it.
  defp degraded_sentence(session, node) do
    "adapter for #{session.harness}/#{session.identity_name} on host #{session.host} is degraded " <>
      degraded_detail(node) <> "; see /version"
  end

  defp degraded_detail(%{"consecutiveFailures" => failures, "cause" => cause}),
    do: "after #{failures} consecutive failures (last failure: #{JSON.encode!(cause)})"

  defp degraded_detail(%{"consecutiveFailures" => failures}),
    do: "after #{failures} consecutive failures (last failure unknown)"

  defp degraded_detail(_node), do: "(host unreachable or adapter failing; cause unknown)"

  # Check when the lane claims the turn. An accepted or already queued turn
  # can outlive the credentials that made its placement usable.
  @doc false
  def admit_turn_route(_db, %{harness: "antigravity"} = session, _turn) do
    cond do
      not Tightbeam.FeatureFlags.antigravity_interactive?() ->
        disabled_turn_route(session, "Antigravity is not enabled on this gateway.")

      not Tightbeam.Harness.Antigravity.configured?() ->
        disabled_turn_route(
          session,
          "Antigravity requires a configured runtime and native profile."
        )

      true ->
        :ok
    end
  end

  def admit_turn_route(db, %{harness: harness, host: host} = session, _turn) do
    case TerminalCredentialFailure.get_open(db, host, harness) do
      %{id: id} ->
        disabled_turn_route(session, "Credential failure #{id} is still open.")

      nil ->
        case turn_credential_refusal(session) do
          {:refused, reason} -> disabled_turn_route(session, reason)
          :not_applicable -> :ok
        end
    end
  end

  defp disabled_turn_route(%{harness: harness, host: host}, reason) do
    {:error,
     %{
       code: "harness_route_disabled",
       message: "Tightbeam cannot run #{harness} on host #{host}. #{reason}"
     }}
  end

  defp turn_failure_reason(%{code: "harness_route_disabled", message: message}, _, _),
    do: message

  defp turn_failure_reason(reason, classified, session) do
    case turn_credential_refusal(session) do
      {:refused, message} -> message
      :not_applicable -> selection_refusal_text(reason) || classified
    end
  end

  defp admit_claimed_turn_route(_db, _session, %{account_slot: "acct_" <> _}), do: :ok
  defp admit_claimed_turn_route(db, session, turn), do: admit_turn_route(db, session, turn)

  defp checkout_adapter(session, config, turn) do
    coordinator = Map.get(config, :adapter_coordinator, Tightbeam.AdapterCoordinator)

    case adapter_for_route(coordinator, session, turn, true) do
      {:ok, adapter, generation} ->
        {:ok, adapter, generation}

      {:error, :degraded} ->
        {:error, degraded_sentence(session, nil)}

      {:error, {:diagnosed, :degraded, node}} ->
        {:error, degraded_sentence(session, node)}

      {:error, {:parked, detail}} ->
        {:error,
         "adapter for #{session.harness} on host #{session.host} is being parked: #{detail}"}

      {:error, {:park_fenced, detail}} ->
        {:error,
         "adapter for #{session.harness} on host #{session.host} remains fenced by an incomplete park: #{inspect(detail)}"}

      {:error, {:launch_refused, refusal}} ->
        {:error, adapter_launch_refusal(refusal)}

      {:error, reason} ->
        {:error,
         "adapter for #{session.harness}/#{session.identity_name} on host #{session.host} is unavailable: #{inspect(reason)}"}
    end
  end

  @doc false
  def adapter_launch_refusal(%{code: code, message: message})
      when is_binary(code) and is_binary(message),
      do: %{code: code, message: message}

  @doc false
  def mcp_servers_for_archetype(archetype_name, archetypes \\ Archetypes) do
    archetype_name
    |> archetypes.get()
    |> Kernel.||(archetypes.builtin_default())
    |> archetypes.acp_mcp_servers()
  end

  # A turn uses the selection named on the session once. A refused preference
  # belongs to its caller to investigate; the gateway never advances the role
  # list or picks another harness from a catalog.
  defp configured_turn_session(config, db, adapter, generation, session, turn) do
    case harness_session(config, db, adapter, generation, session, turn.seq, turn) do
      {:ok, sid} ->
        running =
          case Adapter.current_model_for_turn(adapter, sid) do
            {:ok, %Model{} = actual} -> model_selection_snapshot(actual)
            _ -> "not reported by #{session.harness}"
          end

        record_model_selection_attempt(
          db,
          session.session_key,
          session.model,
          %{status: "accepted", harness: session.harness, readback: running}
        )

        {:ok,
         %{
           harness_session_id: sid,
           adapter: adapter,
           generation: generation,
           session: session
         }}

      {:error, reason} = error ->
        record_model_selection_attempt(
          db,
          session.session_key,
          session.model,
          failed_model_selection_outcome(reason)
        )

        error
    end
  end

  defp model_selection_record_reason(reason), do: ErrorDiagnostic.classified(reason)

  defp model_selection_snapshot(nil), do: "unavailable"

  defp model_selection_snapshot(%Model{} = model) do
    %{family: model.family, effort: model.effort, context: model.context}
  end

  defp failed_model_selection_outcome(reason) do
    %{
      status: "failed",
      reason: error_sentence(reason),
      classification: ErrorDiagnostic.encode_term(ErrorDiagnostic.classified(reason)),
      original_reason: ErrorDiagnostic.encode_term(reason),
      diagnostic: ErrorDiagnostic.of(reason)
    }
  end

  defp record_model_selection_attempt(db, session_key, model, outcome) do
    :ok =
      EventLog.lifecycle(
        db,
        "model_selection_attempt",
        session_key,
        JSON.encode!(Map.merge(%{model: model_selection_snapshot(model)}, outcome))
      )
  end

  defp harness_session(config, db, adapter, generation, session, turn_seq, route, lost \\ nil) do
    slot = route_slot(route)
    account_id = Map.get(route, :account_id)

    previous_account =
      account_id && Tightbeam.ProviderAccounts.pointer_account(db, session.session_key)

    changed_account? = is_binary(previous_account) and previous_account != account_id

    cwd = Placement.holder_workdir(config, session)
    mcp_servers = mcp_servers_for_archetype(session.archetype)
    harness = Harness.parse!(session.harness).id()

    result =
      case Org.current_pointer(db, session.session_key) do
        nil ->
          revision = Identity.live_revision!(config.base_dir)
          snapshot = served_snapshot(config, session, harness, revision)

          with_home_pin_lock(harness, session.host, slot, fn ->
            # Pin the shared home to THIS session's model, then session/new,
            # ATOMICALLY per adapter. The harness re-reads its projected home at
            # every session/new (observed live), so pinning the
            # selected model here is what makes the adapter offer and accept it —
            # acceptance tracks selection, killing accepted-then-dead for spawn.
            # The lock keeps a concurrent session's pin from clobbering ours in
            # the window before the adapter reads the file.
            pin_home_to_session_model(config, session, harness, slot)
            residency = running_model_residency(account_id)

            with {:ok, sid} <-
                   new_harness_session(
                     db,
                     adapter,
                     session,
                     cwd,
                     mcp_servers,
                     snapshot.guidance
                   ) do
              Org.append_pointer(db, session.session_key, sid, "created", residency)
              stamp_session_identity(db, session.session_key, snapshot)
              {:ok, sid}
            end
          end)

        pointer ->
          leave_engine(config, db, session, pointer, route)
          sid = pointer.harness_session_id

          lost_reason =
            case lost do
              {^sid, reason} -> reason
              _ -> nil
            end

          # The adapter PROCESS is the authority on residency: stamped
          # generations reset across boots and can spuriously match.
          residency =
            if lost_reason, do: false, else: account_residency(adapter, sid, changed_account?)

          case residency do
            true ->
              with :ok <- push_known_model_for_turn(adapter, sid, session.model),
                   :ok <-
                     Tightbeam.ProviderAccounts.record_pointer_account(
                       db,
                       session.session_key,
                       sid,
                       account_id
                     ) do
                {:ok, sid}
              end

            false ->
              revision = session.identity_revision || Identity.live_revision!(config.base_dir)

              snapshot = served_snapshot(config, session, harness, revision)

              with_home_pin_lock(harness, session.host, slot, fn ->
                # Same atomic [pin -> provision] as the fresh-session branch;
                # session/load also re-reads the projected home, so the resumed
                # session's model is offered and accepted rather than dying on an
                # org-default pin. Held across the load (and its new-session
                # fallback) so no concurrent session re-pins the shared home mid
                # provision.
                pin_home_to_session_model(config, session, harness, slot)

                AdapterCoordinator.with_load_slot(
                  Tightbeam.AdapterCoordinator,
                  session.host,
                  fn ->
                    residency = running_model_residency(account_id)

                    load = fn ->
                      Adapter.load_session_for_turn(
                        adapter,
                        pointer.harness_session_id,
                        session.model,
                        cwd,
                        mcp_servers,
                        snapshot.guidance
                      )
                    end

                    {loaded, missing?} =
                      case lost_reason do
                        nil ->
                          loaded = load.()

                          # Claude's adapter gives the same answer when its program
                          # dies while starting, so ask again before giving up the
                          # conversation.
                          loaded =
                            if missing_conversation?(harness, loaded), do: load.(), else: loaded

                          {loaded, missing_conversation?(harness, loaded)}

                        reason ->
                          {{:error, reason}, true}
                      end

                    # Branch on the classification; a returned error keeps its
                    # carrier for the turn record.
                    case ErrorDiagnostic.classified(loaded) do
                      {:ok, _pushed_or_unknown} ->
                        Org.append_pointer(
                          db,
                          session.session_key,
                          pointer.harness_session_id,
                          "loaded",
                          residency
                        )

                        stamp_session_identity(db, session.session_key, snapshot)
                        {:ok, pointer.harness_session_id}

                      {:error, {:model_apply_failed, _reason}} ->
                        loaded

                      {:error, {:mode_apply_failed, _reason}} ->
                        loaded

                      # An adapter that could not answer has NOT told us the harness
                      # lost the session; falling back would forfeit the model
                      # context over an adapter fault and record a false
                      # pointer_fallback.
                      {:error, {:adapter_unavailable, _reason}} ->
                        loaded

                      {:error, {:codex_identity_projection_failed, _reason}} ->
                        loaded

                      {:error, _reason} when harness == :antigravity and not missing? ->
                        loaded

                      {:error, _reason}
                      when (changed_account? or slot != "shared") and not missing? ->
                        loaded

                      {:error, lost} ->
                        # Spec §pointer chain: reason "fallback" — the harness lost
                        # the session; start fresh, on the record. The harness's
                        # own context is gone; the session's recent history is
                        # handed to the new conversation as for a harness move.
                        # A fallback is a memory loss: the WHY goes on the record.
                        Tightbeam.EventLog.lifecycle(
                          db,
                          "pointer_fallback",
                          session.session_key,
                          inspect(lost)
                        )

                        handoff =
                          replacement_handoff(config, db, session, %{
                            seq: turn_seq,
                            message_id: route[:message_id]
                          })

                        guidance =
                          case handoff do
                            {:guidance, records} ->
                              append_durable_session_handoff(snapshot.guidance, records)

                            _ ->
                              snapshot.guidance
                          end

                        with {:ok, sid} <-
                               new_harness_session(
                                 db,
                                 adapter,
                                 session,
                                 cwd,
                                 mcp_servers,
                                 guidance
                               ) do
                          append_replacement_pointer(db, session, sid, residency, fn txn ->
                            if handoff == :first_turn do
                              {:ok, _context_id} =
                                HarnessSwitchContext.capture_switch_in_txn(
                                  txn,
                                  session,
                                  session.harness,
                                  session.model,
                                  harness_switch_payload_evidence(
                                    harness,
                                    cwd,
                                    guidance,
                                    mcp_servers
                                  )
                                )
                            end
                          end)

                          stamp_session_identity(db, session.session_key, snapshot)

                          append_session_restart_marker(
                            db,
                            session.session_key,
                            pointer.harness_session_id,
                            sid
                          )

                          {:ok, sid}
                        end
                    end
                  end
                )
              end)

            {:error, _reason} = error ->
              error
          end
      end

    key = route_adapter_key(session, route)

    case enrich_adapter_unavailable(config, result, key, generation) do
      {:ok, sid} ->
        if is_integer(turn_seq), do: :ok = Ledger.stamp_adapter(db, turn_seq, generation)
        {:ok, sid}

      error ->
        error
    end
  end

  defp missing_conversation?(harness, {:error, reason}),
    do: Harness.conversation_missing?(harness, reason)

  defp missing_conversation?(_harness, _loaded), do: false

  # How a conversation that replaces a lost one learns the session's history:
  # the same two ways a harness move does. A move whose handoff has not reached
  # a prompt yet still delivers that one.
  defp replacement_handoff(config, db, session, turn) do
    %{records: records} = durable_session_handoff(db, session.session_key)

    cond do
      records == [] -> nil
      HarnessSwitchContext.handoff_waiting?(db, turn, session) -> nil
      config[:harness_switch_context_enabled] && match?(%Model{}, session.model) -> :first_turn
      true -> {:guidance, records}
    end
  end

  defp append_replacement_pointer(db, session, sid, residency, before_append) do
    case DB.transaction(db, fn txn ->
           before_append.(txn)
           Org.append_pointer_in_txn(txn, session.session_key, sid, "fallback", residency)
         end) do
      {:ok, pointer} -> pointer
      {:error, error} -> raise error
    end
  end

  defp running_model_residency(nil), do: nil

  defp running_model_residency(account_id),
    do: {account_id, Tightbeam.RunningModel.observation_stamp()}

  # Re-pin the shared {harness, host} home to the session's resolved model so the
  # harness adapter offers and accepts it at the next session/new or session/load
  # (both re-read the projected home — observed live). Called only on
  # the two branches that push a fresh model to the adapter (create,
  # resume-after-adapter-loss), never the resident-turn common path, so most
  # turns pay nothing. Idempotent when the model is unchanged: the home reconcile
  # is manifest-gated, so an unchanged pin writes nothing, and a change rewrites
  # only the home's owned projection (sessions and history are preserved
  # byte-for-byte). A nil session model falls back to the org default, matching
  # adapter cold-boot. WHICH file the pin lands in and how the model is spelled
  # there stays the harness's business (Harness.reconcile_home/3).
  defp account_residency(adapter, sid, changed_account?) do
    case Adapter.knows_session_for_turn?(adapter, sid) do
      true when changed_account? ->
        case Adapter.close_session(adapter, sid) do
          :ok -> false
          {:error, _reason} = error -> error
        end

      residency ->
        residency
    end
  end

  # Before a conversation is loaded on `route`'s engine, close it on the engine
  # it leaves, on another account or host: a copy left open there can act on its
  # own, for example when one of its background tasks ends. Returns whether it
  # moves. A close that fails does not stop the move; close_runtime/8 records
  # what may still be open.
  defp leave_engine(config, db, session, pointer, route) do
    close_other_sandbox_side(config, db, session, pointer, route)
    left = resident_route(db, session)
    source = %{session | host: pointer.machine}
    key = route_adapter_key(source, left)
    moves? = key != route_adapter_key(session, route)

    if moves? do
      coordinator = Map.get(config, :adapter_coordinator, AdapterCoordinator)
      sid = pointer.harness_session_id

      if session_engine?(source, left) do
        close_runtime(config, db, source, left, nil, sid, :superseded, "process:tightbeam")
      else
        # An engine that is not running holds no conversation.
        with {:ok, adapter} <- AdapterCoordinator.running_adapter(coordinator, key) do
          close_runtime(
            config,
            db,
            source,
            left,
            adapter,
            sid,
            :superseded,
            "process:tightbeam"
          )
        end
      end
    end

    moves?
  end

  # An archetype that gained or lost `[sandbox]`, or changed account, leaves a
  # process or an open conversation on the engine its session ran on before.
  defp close_other_sandbox_side(config, db, session, pointer, route) do
    coordinator = Map.get(config, :adapter_coordinator, AdapterCoordinator)
    close_sandbox_workers(coordinator, db, session.session_key, route_adapter_key(session, route))

    if Tightbeam.Archetypes.sandboxed?(session) do
      open = %{session | archetype: nil}
      open_route = resident_route(db, session)

      with {:ok, adapter} <-
             AdapterCoordinator.running_adapter(coordinator, route_adapter_key(open, open_route)),
           true <- Adapter.knows_session?(adapter, pointer.harness_session_id) do
        close_runtime(
          config,
          db,
          open,
          open_route,
          adapter,
          pointer.harness_session_id,
          :superseded,
          "process:tightbeam"
        )
      end
    end

    :ok
  end

  # Close a session's sandboxed processes, except the one it is about to use.
  defp close_sandbox_workers(coordinator, db, session_key, keep \\ nil) do
    if Tightbeam.FeatureFlags.archetype_sandbox?() do
      for key <- AdapterCoordinator.sandbox_keys(coordinator, session_key), key != keep do
        with {:error, reason} <- AdapterCoordinator.close_adapter(coordinator, key),
             do: EventLog.lifecycle(db, "adapter_park_failed", session_key, inspect(reason))
      end
    end

    :ok
  end

  # The home a session's conversation is served from: the account's, or a
  # sandboxed session's own.
  defp pinned_home_key(session, harness, slot) do
    if Tightbeam.Archetypes.sandboxed?(session),
      do: Harness.session_slot_adapter_key(Harness.module!(harness), session, slot),
      else: {harness, slot, session.host}
  end

  defp pin_home_to_session_model(config, session, harness, slot) do
    deliver_opts = if config[:sh], do: [sh: config.sh], else: []

    Placement.deliver_home(
      config,
      pinned_home_key(session, harness, slot),
      Keyword.put(deliver_opts, :model, session.model)
    )
  end

  # `:noproc` means the adapter died before this call went out, so the call
  # itself carries no reason — the coordinator's record of that death does.
  # Without this, a fast-failing boot reaches the turn as an unactionable
  # ":noproc" (spec s4-operability-v1 §Defect 1: the reason must name the
  # spawn error).
  defp enrich_adapter_unavailable(
         config,
         {:error, {:adapter_unavailable, :noproc}},
         key,
         generation
       ) do
    coordinator = Map.get(config, :adapter_coordinator, Tightbeam.AdapterCoordinator)

    # ATTEMPT-SCOPED: ask only for the death of the generation this turn checked
    # out. If the coordinator has not yet processed that :DOWN — or the record
    # belongs to a PREVIOUS attempt — we get nil and say the cause is unrecorded.
    # Mislabelling a new death with its predecessor's reason would be worse than
    # saying less (cross-review F4).
    failure = AdapterCoordinator.last_failure(coordinator, key, generation)

    cond do
      error = Adapter.account_limit(failure) ->
        {:error, error}

      is_nil(failure) ->
        {:error,
         {:adapter_unavailable, "adapter is not running; no failure is recorded for this attempt"}}

      true ->
        {:error, {:adapter_unavailable, Adapter.failure_text(failure)}}
    end
  rescue
    exception -> unreadable_adapter_failure(:error, exception, __STACKTRACE__)
  catch
    :exit, reason -> unreadable_adapter_failure(:exit, reason, __STACKTRACE__)
  end

  # An account that is out of usage refuses its engine's start-up check as it
  # refuses a prompt, so the turn fails with the provider's error.
  defp enrich_adapter_unavailable(_config, result, _key, _generation),
    do: Adapter.start_refusal(result)

  # `:noproc` already proves the adapter is not running; only the lookup of WHY
  # failed, so both facts are kept rather than reading as a clean "no record".
  defp unreadable_adapter_failure(kind, reason, stacktrace) do
    node = ErrorDiagnostic.caught(kind, reason, stacktrace, operation: "last_failure")

    {:error,
     {:adapter_unavailable,
      "adapter is not running; its failure record could not be read: " <> JSON.encode!(node)}}
  end

  defp new_harness_session(db, adapter, session, cwd, mcp_servers, guidance) do
    with {:ok, sid} <-
           Adapter.new_session_for_turn(adapter, session.model, cwd, mcp_servers, guidance),
         :ok <- capture_created_model(db, adapter, session, sid) do
      {:ok, sid}
    end
  end

  defp capture_created_model(_db, _adapter, %{model: %Model{}}, _sid),
    do: :ok

  defp capture_created_model(db, adapter, session, sid) do
    case Adapter.current_model_for_turn(adapter, sid) do
      {:ok, %Model{} = reported_model} ->
        _ = Org.set_model(db, session.session_key, reported_model, session.provider)
        :ok

      {:error, :model_readback_unavailable} ->
        :ok

      {:error, _reason} = error ->
        error
    end
  end

  defp served_snapshot(config, session, harness, revision) do
    session =
      Map.put(session, :ephemeral, Tightbeam.Ephemeral.session?(config.db, session.session_key))

    config
    |> complete_session_snapshot(session, harness, revision)
    |> then(fn snapshot ->
      if session[:ephemeral],
        do: snapshot,
        else: Placement.materialize_identity(config, session, snapshot)
    end)
  end

  defp complete_session_snapshot(config, session, harness, revision) do
    snapshot = Identity.snapshot_at!(config.base_dir, revision, session.archetype, harness)
    complete_session_snapshot(config, session, snapshot)
  end

  # The session-specific part of a served snapshot, over an archetype snapshot
  # the caller already holds.
  defp complete_session_snapshot(config, session, snapshot) do
    guidance = append_transcript_self_inspection(snapshot.guidance, session.session_key)

    guidance =
      case Tightbeam.SubtreeGuidance.section(config.db, session.session_key) do
        nil -> guidance
        section -> guidance <> "\n\n" <> section
      end

    guidance =
      if session[:ephemeral] do
        guidance <>
          "\n\nYou are an ephemeral helper. " <>
          "Return your report as your final message. You retire after this turn. " <>
          "For CLI calls set TIGHTBEAM_URL=#{inspect(Application.get_env(:tightbeam, :advertised_url) || "http://127.0.0.1:#{config.port}")} " <>
          "and TIGHTBEAM_TOKEN=#{inspect(session.cli_token)} in the command environment."
      else
        guidance
      end

    %{
      snapshot
      | guidance: guidance,
        guidance_digest: :crypto.hash(:sha256, guidance) |> Base.encode16(case: :lower)
    }
  end

  defp append_transcript_self_inspection(guidance, session_key) do
    transcript_command =
      "tightbeam transcript --session #{inspect(session_key)} --limit 50 --no-notices --format text"

    guidance <>
      "\n\n## Inspect recent Tightbeam transcript\n\n" <>
      "Before continuing, inspect this session's recent Tightbeam transcript. " <>
      "Run `#{transcript_command}` and read only the bounded result you need. " <>
      "Do not replay or inject earlier messages, and do not assume another " <>
      "harness's private memory transferred."
  end

  defp role_create_result(db, call) do
    case creation_caller(db, call) do
      nil ->
        %{code: "unknown_caller"}

      %{code: _} = error ->
        error

      caller ->
        with :ok <-
               creation_binding_allowed(
                 db,
                 call.origin,
                 caller.owner_user_id,
                 call.params[:bind]
               ) do
          case Roles.create_with_firehose!(
                 db,
                 call.params[:name],
                 caller.owner_user_id,
                 call.params[:bind],
                 call
               ) do
            {:error, error} -> error
            role -> %{role: role}
          end
        else
          {:error, error} -> error
        end
    end
  end

  defp identity_edit_result(config, db, call) do
    p = call.params
    target = identity_edit_target(p)

    candidate =
      Identity.edit!(
        config.base_dir,
        p[:archetype],
        target,
        p[:content],
        call.origin
      )

    publish_identity_candidate(config, db, call, candidate, %{})
  end

  defp identity_edit_target(%{skill: name, remove: remove}) when is_binary(name),
    do: {:skill, name, remove}

  defp identity_edit_target(%{manifest: true}), do: :manifest
  defp identity_edit_target(%{operating_manual: true}), do: :operating_manual
  defp identity_edit_target(%{guidance: name}) when is_binary(name), do: {:guidance, name}
  defp identity_edit_target(_params), do: :guidance

  defp identity_relearn_result(config, _db, %{params: %{action: "abort"}}) do
    :ok = Identity.abort_relearn!(config.base_dir)
    %{state: "aborted", live_revision: Identity.live_revision!(config.base_dir)}
  end

  defp identity_relearn_result(config, db, %{params: %{action: "resolve"}} = call) do
    candidate = Identity.resolve_relearn!(config.base_dir, call.origin)

    publish_relearn(config, db, call, candidate)
  end

  defp identity_relearn_result(config, db, call) do
    case Identity.relearn!(config.base_dir, call.origin, call.params[:source]) do
      {:ok, candidate} ->
        publish_relearn(config, db, call, candidate)

      {:conflict, paths} ->
        %{
          state: "relearn-conflicted",
          conflicting_paths: paths,
          live_revision: Identity.live_revision!(config.base_dir)
        }
        |> Map.merge(Identity.relearn_conflict_details(config.base_dir))

      {:error, message} ->
        %{
          state: "relearn-failed",
          code: "relearn_failed",
          message: message,
          live_revision: Identity.live_revision!(config.base_dir)
        }
    end
  end

  defp publish_relearn(config, db, call, candidate) do
    dispositions = Identity.relearn_dispositions(config.base_dir, candidate.candidate_revision)
    sources = Identity.relearn_sources(config.base_dir, candidate.candidate_revision)

    publish_identity_candidate(config, db, call, candidate, %{
      state: "published",
      path_dispositions: dispositions,
      kungfu_sources: sources
    })
    |> with_relearn_setup(config, db)
  end

  defp with_relearn_setup(%{state: "published"} = result, config, db) do
    Map.put(result, :setup, Sentinels.setup_all(config.base_dir, db, Placement.local_host_name()))
  end

  defp with_relearn_setup(result, _config, _db), do: result

  defp harness_env_set(db, call) do
    p = call.params

    case Placement.set_env_overlay_with_firehose(
           db,
           p.host,
           p.harness,
           p.name,
           p.value,
           call.origin,
           call
         ) do
      %{projection: projection, changed: changed} ->
        %{
          host_environment: StateResources.host_environment(projection),
          changed: changed,
          effect: "takes effect on next #{p.harness} adapter start on #{p.host}"
        }

      {:error, denial} ->
        denial
    end
  end

  defp harness_env_unset(db, call) do
    p = call.params
    result = Placement.unset_env_overlay_with_firehose(db, p.host, p.harness, p.name, call)

    %{
      host_environment: result.projection && StateResources.host_environment(result.projection),
      changed: result.changed,
      removed: result.changed
    }
  end

  # A sentinel's settings live on the gateway's own host, in the sentinel's scope.
  # Results carry names only, never values.
  defp sentinel_env_target(config, params) do
    host = Placement.local_host_name()

    cond do
      Map.get(params, :harness) != nil ->
        {:error,
         %{
           code: "sentinel_scope_conflict",
           message:
             "sentinel_scope_conflict rule: --sentinel and --harness name different scopes; use one"
         }}

      Map.get(params, :host) not in [nil, host] ->
        {:error,
         %{
           code: "sentinel_host_not_local",
           message:
             "sentinel_host_not_local rule: sentinels run on the gateway's host #{host}, " <>
               "not #{params.host}"
         }}

      true ->
        with {:ok, sentinel} <- Sentinels.resolve(config.base_dir, params.sentinel),
             do: {:ok, sentinel, host}
    end
  end

  defp sentinel_env_set(config, db, call) do
    p = call.params

    with {:ok, sentinel, host} <- sentinel_env_target(config, p),
         {:ok, %{changed: changed}} <-
           Placement.set_sentinel_env(
             db,
             host,
             Sentinels.scope(sentinel.qualified),
             p.name,
             p.value,
             call.origin,
             call
           ) do
      %{
        sentinel: sentinel.qualified,
        host: host,
        name: p.name,
        changed: changed,
        effect: "takes effect on next start of #{sentinel.qualified}"
      }
    else
      {:error, denial} -> denial
    end
  end

  defp sentinel_env_list(config, db, call) do
    case sentinel_env_target(config, call.params) do
      {:ok, sentinel, host} ->
        %{
          sentinel: sentinel.qualified,
          host: host,
          requires: sentinel.requires,
          missing: Sentinels.missing_settings(db, host, sentinel),
          settings:
            db
            |> Placement.env_overlays(host, Sentinels.scope(sentinel.qualified))
            |> Enum.map(&%{name: &1.name, set_by: &1.set_by, set_at: &1.set_at})
        }

      {:error, denial} ->
        denial
    end
  end

  defp sentinel_env_unset(config, db, call) do
    p = call.params

    case sentinel_env_target(config, p) do
      {:ok, sentinel, host} ->
        removed =
          Placement.unset_sentinel_env(
            db,
            host,
            Sentinels.scope(sentinel.qualified),
            p.name,
            call
          )

        %{
          sentinel: sentinel.qualified,
          host: host,
          name: p.name,
          changed: removed,
          removed: removed
        }

      {:error, denial} ->
        denial
    end
  end

  defp kungfu_setup_result(config, db, name) do
    case Sentinels.setup(config.base_dir, db, Placement.local_host_name(), name) do
      %{learned: true} = setup ->
        Map.delete(setup, :learned)

      %{learned: false} ->
        %{
          code: "kungfu_not_learned",
          message: "kungfu_not_learned rule: #{name} is not learned; run: tightbeam learn #{name}"
        }
    end
  end

  # A learned bundle's result carries its setup computation, so the caller sees
  # what remains before its sentinels run.
  defp identity_learn_result(config, db, call) do
    case learn_result(config, db, call) do
      %{state: state} = result when state in ["published", "already-learned"] ->
        setup = Sentinels.setup(config.base_dir, db, Placement.local_host_name(), result.kungfu)

        Map.put(result, :setup, Map.delete(setup, :learned))

      result ->
        result
    end
  end

  defp learn_result(config, db, call) do
    {name, source, outcome} =
      Identity.learn_from!(config.base_dir, call.params.name, call.origin)

    learned =
      if source,
        do: %{kungfu: name, source: Identity.public_source(source)},
        else: %{kungfu: name}

    case outcome do
      {:ok, candidate} ->
        publish_identity_candidate(
          config,
          db,
          call,
          candidate,
          Map.put(learned, :state, "published")
        )

      {:noop, revision} ->
        load_law!(config)
        Map.merge(learned, %{state: "already-learned", live_revision: revision})

      {:conflict, paths} ->
        Map.merge(learned, %{
          state: "relearn-conflicted",
          conflicting_paths: paths,
          provenance_conflicts: Identity.provenance_conflicts(config.base_dir),
          live_revision: Identity.live_revision!(config.base_dir)
        })

      {:error, message} ->
        %{
          state: "learn-failed",
          code: "learn_failed",
          message: message,
          live_revision: Identity.live_revision!(config.base_dir)
        }
    end
  end

  defp identity_unlearn_result(config, db, call) do
    name = call.params.name
    archetypes = Identity.bundle_archetype_names!(config.base_dir, name)

    result =
      release_identity_unlearn(config, db, call, name, archetypes, fn ->
        Identity.unlearn!(config.base_dir, name, call.origin)
      end)

    complete_identity_unlearn_cleanup(db, name, result)
  end

  defp complete_identity_unlearn_cleanup(db, name, %{state: "published"} = result) do
    :ok = Sentinels.remove_bundle(db, Placement.local_host_name(), name)
    :ok = SentinelSupervisor.reconcile()
    result
  end

  defp complete_identity_unlearn_cleanup(_db, _name, result), do: result

  defp release_identity_unlearn(config, db, call, name, archetypes, prepare) do
    case Org.release_archetypes(db, archetypes, prepare, fn candidate ->
           case AdminProjection.begin_identity_publication(
                  db,
                  Map.fetch!(call, :invocation_id),
                  candidate,
                  call.origin
                ) do
             {:ok, marker} ->
               case Identity.publish_live!(config.base_dir, candidate) do
                 {:ok, revision} ->
                   load_law!(config)
                   {:published, marker, revision}

                 {:error, error} ->
                   {:denied, marker, error}
               end

             {:error, error} ->
               {:marker_failed, error}
           end
         end) do
      {:referenced, references} ->
        unlearn_referenced_result(name, references)

      {:released, {:published, marker, revision}} ->
        stamp_served_publication(
          config,
          db,
          call,
          %{state: "published", kungfu: name, live_revision: revision},
          before_stamp: fn txn ->
            AdminProjection.finish_identity_publication_in_txn(txn, marker, "accepted")
          end
        )

      {:released, {:denied, marker, error}} ->
        {:ok, :ok} =
          DB.transaction(db, fn txn ->
            AdminProjection.finish_identity_publication_in_txn(
              txn,
              marker,
              "denied",
              error.code,
              error
            )
          end)

        error

      {:released, {:marker_failed, error}} ->
        ErrorDiagnostic.put(
          %{
            state: "unlearn-failed",
            code: "identity_marker_failed",
            message: Exception.message(error),
            live_revision: Identity.live_revision!(config.base_dir)
          },
          marker_failure(error)
        )
    end
  end

  defp stamp_served_publication(config, db, call, result, opts \\ []) do
    case AdminProjection.stamp_publication(
           db,
           call,
           AdminProjection.served_entries(db, config.base_dir),
           opts
         ) do
      {:ok, changed} ->
        if Enum.any?(changed, &Map.has_key?(&1, "liveRevision")),
          do: emit_identity_staleness_alarm(db)

        result

      {:error, error} ->
        error
    end
  end

  defp accepted_without_state(db, call) do
    case DB.transaction(db, fn txn ->
           Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  defp publish_identity_candidate(config, db, call, candidate, result) do
    invocation_id = Map.get(call, :invocation_id, "identity-" <> Tightbeam.Id.uuid4())

    with {:ok, marker} <-
           AdminProjection.begin_identity_publication(
             db,
             invocation_id,
             candidate,
             call.origin
           ) do
      case marker.state do
        "accepted" ->
          stamp_served_publication(
            config,
            db,
            call,
            Map.put(result, :live_revision, marker.candidate_revision)
          )

        "denied" ->
          identity_denial_result(marker)

        "pending" ->
          case Identity.publish_live!(config.base_dir, candidate) do
            {:ok, revision} ->
              load_law!(config)

              stamp_served_publication(
                config,
                db,
                call,
                Map.put(result, :live_revision, revision),
                before_stamp: fn txn ->
                  AdminProjection.finish_identity_publication_in_txn(txn, marker, "accepted")
                end
              )

            {:error, error} ->
              {:ok, :ok} =
                DB.transaction(db, fn txn ->
                  AdminProjection.finish_identity_publication_in_txn(
                    txn,
                    marker,
                    "denied",
                    error.code,
                    error
                  )
                end)

              error
          end
      end
    else
      {:error, error} ->
        ErrorDiagnostic.put(
          %{code: "identity_marker_failed", message: Exception.message(error)},
          marker_failure(error)
        )
    end
  end

  # The transaction already consumed the stack; the exception's type is kept.
  defp marker_failure(error),
    do: ErrorDiagnostic.from_reason(error, operation: "begin_identity_publication")

  defp unlearn_referenced_result(name, references) do
    sessions = Enum.filter(references, &(&1.kind == "session"))
    setting = Enum.find(references, &(&1.kind == "setting"))
    session_names = Enum.map(sessions, & &1.session_key)

    descriptions =
      [
        if(session_names != [], do: "sessions: #{Enum.join(session_names, ", ")}"),
        if(setting, do: "default-archetype setting: #{setting.archetype}")
      ]
      |> Enum.reject(&is_nil/1)

    %{
      state: "referenced",
      code: "kungfu_referenced",
      message: "cannot unlearn #{name}; #{Enum.join(descriptions, "; ")}",
      sessions:
        Enum.map(
          sessions,
          &%{session_key: &1.session_key, state: &1.state, archetype: &1.archetype}
        ),
      setting: setting && setting.archetype,
      references: references
    }
  end

  defp identity_repoint_result(config, db, call) do
    with {:ok, resolved_archetype} <- Archetypes.resolve(call.params.archetype) do
      archetype = resolved_archetype.name

      result =
        case Org.get(db, call.session_key) do
          nil ->
            {:error, :not_found}

          %{state: "retired"} ->
            repoint_session_record(db, call.session_key, archetype)

          %{kind: "main"} = session ->
            repoint_main_session(config, db, session, archetype)

          %{is_built_in: true} = session ->
            repoint_main_session(config, db, session, archetype)

          _session ->
            {:error, :not_repointable}
        end

      case result do
        {:ok, session} ->
          %{
            state: "repointed",
            session_key: session.session_key,
            archetype: session.archetype
          }

        {:error, %{code: code} = error}
        when code in ["unknown_archetype", "qualified_archetype_required"] ->
          error

        {:error, :not_found} ->
          %{code: "not_found", message: "unknown session: #{call.session_key}"}

        {:error, :not_repointable} ->
          %{
            code: "session_not_retired",
            message: "session #{call.session_key} must be retired before archetype repoint"
          }

        {:error, :turn_in_progress} ->
          turn_in_progress([call.session_key])

        {:error, :archetype_release_in_progress} ->
          %{
            code: "archetype_release_in_progress",
            message: "cannot repoint to #{archetype} while it is being released"
          }

        {:error, reason} ->
          ErrorDiagnostic.put(
            %{
              code: "identity_repoint_failed",
              message:
                "session #{call.session_key} could not change archetype: #{inspect(reason)}"
            },
            ErrorDiagnostic.for_reason(reason, operation: "repoint_archetype")
          )
      end
    else
      {:error, error} -> error
    end
  end

  defp repoint_main_session(config, db, session, archetype) do
    lane_manager = config[:lane_manager] || LaneManager
    LaneManager.ensure_lane_quiet(lane_manager, session.session_key)

    case Tightbeam.SessionLane.at_turn_boundary(session.session_key, fn ->
           run_session_mutation(session.session_key, fn ->
             current = Org.get(db, session.session_key)

             with :ok <- close_repointed_main_session(config, db, current) do
               repoint_session_record(db, session.session_key, archetype)
             end
           end)
         end) do
      {:ok, result} -> result
      :busy -> {:error, :turn_in_progress}
      :no_lane -> {:error, :turn_in_progress}
    end
  end

  defp close_repointed_main_session(config, db, session) do
    pointer = Org.current_pointer(db, session.session_key)

    if pointer do
      if session_engine?(session, resident_route(db, session)) do
        coordinator = config[:adapter_coordinator] || AdapterCoordinator

        AdapterCoordinator.close_adapter(
          coordinator,
          route_adapter_key(session, resident_route(db, session))
        )
      else
        close_resident_main_session(config, db, session, pointer)
      end
    else
      :ok
    end
  end

  defp close_resident_main_session(config, db, session, pointer) do
    coordinator = config[:adapter_coordinator] || AdapterCoordinator

    with {:ok, adapter, _generation} <-
           adapter_for_route(coordinator, session, resident_route(db, session), false) do
      case Adapter.knows_session?(adapter, pointer.harness_session_id) do
        true -> Adapter.close_session(adapter, pointer.harness_session_id)
        false -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp repoint_session_record(db, session_key, archetype) do
    case DB.transaction(db, fn txn ->
           if Archetypes.get(archetype) do
             Org.repoint_archetype_in_txn(txn, session_key, archetype)
           else
             {:error, :unknown_archetype}
           end
         end) do
      {:ok, result} -> result
      {:error, %DB.ReferenceFenceError{}} -> {:error, :archetype_release_in_progress}
      {:error, error} -> raise error
    end
  end

  @doc false
  @spec load_law!(config(), Enumerable.t() | nil) :: [Rules.rule()]
  def load_law!(config, verbs \\ nil) do
    verbs = verbs || config |> handlers() |> Map.keys()

    rules =
      Identity.with_recovery_law!(config.base_dir, fn law_base, revision ->
        Archetypes.load!(law_base)
        Rails.load!(law_base)
        Tightbeam.RuleReferences.warn!(Path.join(law_base, "identity"))

        Rules.load!(config.base_dir, verbs,
          law_base: law_base,
          revision: revision,
          builtin_defaults: true
        )
      end)

    Tightbeam.RowReactions.recover(Map.get(config, :db, Tightbeam.DB))
    Tightbeam.CoordinatorHoldDecisions.changed()
    rules
  end

  defp identity_status_result(config, db, call) do
    identity = Identity.status(config.base_dir)
    live = identity.live_revision

    {sessions, _archetype_snapshots} =
      db
      |> Org.list_for_user("", true)
      |> Enum.map_reduce(%{}, fn session, archetype_snapshots ->
        {read, archetype_snapshots} =
          archetype_snapshot_once(config, live, session, archetype_snapshots)

        expected = complete_session_snapshot(config, session, archetype_snapshot!(read))

        reasons =
          [
            if(
              is_nil(session.identity_render_contract) or
                is_nil(session.identity_guidance_digest),
              do: "missing_render_stamp"
            ),
            if(session.identity_revision != live, do: "revision_mismatch"),
            if(
              not is_nil(session.identity_render_contract) and
                session.identity_render_contract != expected.render_contract,
              do: "contract_mismatch"
            ),
            if(
              not is_nil(session.identity_guidance_digest) and
                session.identity_guidance_digest != expected.guidance_digest,
              do: "guidance_digest_mismatch"
            )
          ]
          |> Enum.reject(&is_nil/1)

        {%{
           session_key: session.session_key,
           identity_revision: session.identity_revision,
           identity_render_contract: session.identity_render_contract,
           identity_guidance_digest: session.identity_guidance_digest,
           expected_identity_revision: live,
           expected_render_contract: expected.render_contract,
           expected_guidance_digest: expected.guidance_digest,
           identity_stale: reasons != [],
           identity_stale_reasons: reasons
         }, archetype_snapshots}
      end)

    guidance =
      case call.params[:archetype] do
        archetype when is_binary(archetype) ->
          Map.new(Harness.all(), fn module ->
            snapshot = Identity.snapshot_at!(config.base_dir, live, archetype, module.id())
            {module.id(), snapshot.guidance}
          end)

        nil ->
          nil
      end

    identity
    |> Map.merge(Rules.status())
    |> Map.put(:sessions, sessions)
    |> maybe_put_guidance(guidance)
  end

  @doc false
  def warn_missing_installed_kungfu(base_dir) do
    if notice = Identity.missing_installed_kungfu_notice(base_dir) do
      Logger.warning(notice)
    end

    :ok
  end

  defp maybe_put_guidance(status, nil), do: status
  defp maybe_put_guidance(status, guidance), do: Map.put(status, :guidance, guidance)

  # The composed archetype guidance and skills depend only on the revision,
  # the archetype and the harness, and reading them costs one git process per
  # guidance file. A pass over many sessions reads each pair once. A failed
  # read is kept too, so every session of that pair reports it without the
  # work being repeated.
  defp archetype_snapshot_once(config, revision, session, archetype_snapshots) do
    key = {session.archetype, session.harness}

    case archetype_snapshots do
      %{^key => read} ->
        {read, archetype_snapshots}

      _ ->
        read =
          try do
            harness = Harness.parse!(session.harness).id()
            {:ok, Identity.snapshot_at!(config.base_dir, revision, session.archetype, harness)}
          rescue
            error -> {:raised, error, __STACKTRACE__}
          end

        {read, Map.put(archetype_snapshots, key, read)}
    end
  end

  defp archetype_snapshot!({:ok, snapshot}), do: snapshot
  defp archetype_snapshot!({:raised, error, stacktrace}), do: reraise(error, stacktrace)

  # A step of `identity apply --all` takes at most this many sessions and stops
  # taking new ones once it has run this long. The client asks for the next
  # step with the returned cursor, so no single request spans the org.
  @identity_apply_step_max 200
  @identity_apply_step_budget_ms 5_000
  # A stamp waits for the org-wide identity lock for a few seconds at most.
  @identity_apply_live_lock_retries 5
  # Reread prompts of one run fall due this far apart. The wake scheduler
  # re-resolves every due prompt in the org each time any recipient becomes
  # ready, so hundreds falling due at once would hold up all other delivery.
  @identity_apply_reread_spacing_ms 1_000

  defp identity_apply_result(config, db, %{params: %{all: true} = params}) do
    sessions = Org.list_for_user(db, "", true)

    case params[:limit] do
      nil ->
        revision = Identity.live_revision!(config.base_dir)
        identity_apply_sessions(config, db, sessions, revision)

      limit ->
        identity_apply_step(config, db, sessions, params[:cursor], limit)
    end
  end

  # A retired session is not a target. `Org.get/2` returns retired rows — retiring
  # is a state flip, not a delete — so the selector has to say so itself; the
  # `--all` query already filters to active. A retired key and an unknown key get
  # the same answer, because apply has nothing to do for either.
  defp identity_apply_result(config, db, %{params: %{session_key: session_key}}) do
    revision = Identity.live_revision!(config.base_dir)

    sessions =
      case Org.get(db, session_key) do
        %{state: "active"} = session -> [session]
        _retired_or_missing -> []
      end

    identity_apply_sessions(config, db, sessions, revision)
  end

  defp identity_apply_sessions(_config, _db, [], _revision),
    do: %{code: "not_found", message: "no matching session"}

  defp identity_apply_sessions(config, db, sessions, revision) do
    {results, _pass} =
      Enum.map_reduce(
        sessions,
        identity_apply_pass(revision, 0),
        &identity_apply_session_result(config, db, &1, &2)
      )

    identity_apply_report(revision, results)
  end

  # What one request carries from session to session: the run's revision, the
  # archetype snapshots read so far, and how many reread prompts the run has
  # scheduled, which spaces the next one.
  defp identity_apply_pass(revision, rereads),
    do: %{revision: revision, archetype_snapshots: %{}, rereads: rereads}

  # One bounded step of `--all`. Sessions are visited in a fixed order grouped
  # by archetype and harness, so a step reads few archetype snapshots and the
  # cursor names a position that later steps can resume from. The cursor also
  # carries the revision the run started with: a publication during the run
  # shows up as `superseded` results instead of a silent mix of revisions. It
  # carries the count of reread prompts scheduled so far, so their spacing
  # continues across steps.
  defp identity_apply_step(config, db, sessions, cursor, limit) do
    with {:ok, limit} <- identity_apply_step_limit(limit),
         {:ok, position} <- identity_apply_position(cursor) do
      ordered = Enum.sort_by(sessions, &identity_apply_order/1)

      {revision, rereads, pending} =
        case position do
          nil ->
            {Identity.live_revision!(config.base_dir), 0, ordered}

          {revision, last, rereads} ->
            {revision, rereads, Enum.drop_while(ordered, &(identity_apply_order(&1) <= last))}
        end

      if ordered == [] do
        identity_apply_sessions(config, db, [], revision)
      else
        budget = Map.get(config, :identity_apply_step_budget_ms, @identity_apply_step_budget_ms)
        deadline = System.monotonic_time(:millisecond) + budget

        {results, pass} =
          pending
          |> Enum.take(limit)
          |> Enum.reduce_while(
            {[], identity_apply_pass(revision, rereads)},
            fn session, {results, pass} ->
              if results != [] and System.monotonic_time(:millisecond) >= deadline do
                {:halt, {results, pass}}
              else
                {result, pass} = identity_apply_session_result(config, db, session, pass)
                {:cont, {[result | results], pass}}
              end
            end
          )

        results = Enum.reverse(results)
        handled = length(results)
        remaining = length(pending) - handled

        next =
          if remaining > 0 do
            last = pending |> Enum.at(handled - 1) |> identity_apply_order()
            Base.url_encode64(JSON.encode!([revision, pass.rereads | last]), padding: false)
          end

        revision
        |> identity_apply_report(results)
        |> Map.merge(%{total: length(ordered), remaining: remaining, cursor: next})
      end
    else
      {:error, message} -> %{code: "invalid", message: message}
    end
  end

  defp identity_apply_order(session),
    do: [session.archetype, session.harness, session.session_key]

  defp identity_apply_step_limit(limit) when is_integer(limit) and limit > 0,
    do: {:ok, min(limit, @identity_apply_step_max)}

  defp identity_apply_step_limit(_limit), do: {:error, "limit must be a positive integer"}

  defp identity_apply_position(nil), do: {:ok, nil}

  defp identity_apply_position(cursor) when is_binary(cursor) do
    with {:ok, encoded} <- Base.url_decode64(cursor, padding: false),
         {:ok, [revision, rereads | [_archetype, _harness, _session_key] = last]} <-
           JSON.decode(encoded),
         true <- Enum.all?([revision | last], &is_binary/1),
         true <- is_integer(rereads) and rereads >= 0 do
      {:ok, {revision, last, rereads}}
    else
      _ -> {:error, "cursor is not one returned by identity apply"}
    end
  end

  defp identity_apply_position(_cursor),
    do: {:error, "cursor is not one returned by identity apply"}

  defp identity_apply_report(revision, results) do
    applied =
      for %{outcome: "applied", session_key: session_key} <- results,
          do: session_key

    complete? =
      Enum.all?(results, fn result ->
        result.outcome in ["applied", "skipped"]
      end)

    %{
      status: if(complete?, do: "complete", else: "partial"),
      complete: complete?,
      identity_revision: revision,
      target_session_keys: Enum.map(results, & &1.session_key),
      applied: applied,
      results: results
    }
  end

  defp identity_apply_session_result(config, db, session, pass) do
    {read, archetype_snapshots} =
      archetype_snapshot_once(config, pass.revision, session, pass.archetype_snapshots)

    spacing =
      Map.get(config, :identity_apply_reread_spacing_ms, @identity_apply_reread_spacing_ms)

    reread_at = System.system_time(:millisecond) + pass.rereads * spacing

    result =
      try do
        identity_apply_session(config, db, session, pass.revision, read, reread_at)
      rescue
        error -> identity_apply_exception_result(session, error)
      catch
        :exit, reason -> identity_apply_failure_result(session, "exit: #{inspect(reason)}")
      end

    rereads =
      if result[:prompt_enqueue] == "recorded_pending",
        do: pass.rereads + 1,
        else: pass.rereads

    {result, %{pass | archetype_snapshots: archetype_snapshots, rereads: rereads}}
  end

  defp identity_apply_session(config, db, session, revision, read, reread_at) do
    case Org.get(db, session.session_key) do
      %{state: "active"} = current ->
        snapshot = identity_apply_snapshot(config, current, session, revision, read)

        case identity_apply_already_current(db, current, snapshot, revision) do
          nil -> identity_apply_locked(config, db, session, revision, read, reread_at)
          result -> result
        end

      _retired_or_missing ->
        identity_apply_skipped_result(session)
    end
  end

  # The listed row chose which archetype snapshot was read. A session whose
  # archetype or harness changed since the listing gets its own read.
  defp identity_apply_snapshot(config, current, listed, revision, read) do
    if current.archetype == listed.archetype and current.harness == listed.harness do
      complete_session_snapshot(config, current, archetype_snapshot!(read))
    else
      harness = Harness.parse!(current.harness).id()
      complete_session_snapshot(config, current, harness, revision)
    end
  end

  # A session whose stamp already matches and whose reread prompt is already
  # recorded needs no write. No lock is taken, and on a file-backed database
  # these reads go to the reader pool, so a repeated pass over an applied org
  # does not use the writer.
  defp identity_apply_already_current(db, session, snapshot, revision) do
    if identity_stamp_matches?(session, snapshot) do
      prompt = identity_apply_prompt(revision)

      {:ok, existing} =
        DB.read_transaction(db, fn txn ->
          case Org.current_pointer_snapshot_in_txn(txn, session.session_key) do
            nil ->
              %{enqueue: "not_required", delivery: "not_required", reread: "not_applicable"}

            _pointer ->
              identity_apply_existing_prompt_in_txn(txn, session.session_key, prompt)
          end
        end)

      if existing do
        %{
          session_key: session.session_key,
          outcome: "applied",
          files: "already_current",
          stamp: "committed",
          prompt_enqueue: existing.enqueue,
          prompt_delivery: existing.delivery,
          reread: existing.reread,
          wake_id: existing[:wake_id]
        }
      end
    end
  end

  # A turn being set up, a model change or a heal holds the session's lock for
  # as long as its adapter call takes. Apply makes one attempt and reports the
  # session as busy rather than wait behind it.
  defp identity_apply_locked(config, db, session, revision, read, reread_at) do
    case try_session_mutation_lock(session.session_key, fn ->
           identity_apply_session_at_revision(config, db, session, revision, read, reread_at)
         end) do
      {:ok, result} when is_map(result) ->
        result

      {:ok, other} ->
        identity_apply_failure_result(session, "session apply lock returned #{inspect(other)}")

      :busy ->
        %{
          session_key: session.session_key,
          outcome: "busy",
          files: "not_started",
          stamp: "not_committed",
          prompt_enqueue: "not_attempted",
          prompt_delivery: "not_started",
          reread: "unconfirmed",
          reason: "a turn is being set up or the session is being changed; apply it again"
        }
    end
  end

  defp identity_apply_session_at_revision(config, db, session, revision, read, reread_at) do
    case Org.get(db, session.session_key) do
      %{state: "active"} = current ->
        # Checked before any file is written: a run that started on an older
        # revision must not put that revision's files over a newer apply.
        case Identity.current_live_revision!(config.base_dir) do
          ^revision ->
            snapshot = identity_apply_snapshot(config, current, session, revision, read)

            files =
              if identity_stamp_matches?(current, snapshot) do
                "already_current"
              else
                Placement.materialize_identity(config, current, snapshot)
                "materialized"
              end

            case config[:on_identity_apply_files] do
              callback when is_function(callback, 0) -> callback.()
              _ -> :ok
            end

            identity_apply_stamp(config, db, current, snapshot, revision, files, reread_at)

          live ->
            identity_apply_superseded_result(session, live, "not_started")
        end

      _retired_or_missing ->
        identity_apply_skipped_result(session)
    end
  end

  # The files are already written when this lock is taken. It covers only the
  # last live check and the stamp, so a publication and other sessions' applies
  # never wait behind one session's file writes.
  defp identity_apply_stamp(config, db, session, snapshot, revision, files, reread_at) do
    case Identity.with_live_revision_lock(
           config.base_dir,
           @identity_apply_live_lock_retries,
           fn
             ^revision ->
               identity_apply_persist_result(db, session, snapshot, revision, files, reread_at)

             live ->
               identity_apply_superseded_result(session, live, files)
           end
         ) do
      :aborted ->
        session
        |> identity_apply_failure_result("the identity lock stayed busy; apply it again")
        |> Map.put(:files, files)

      result ->
        result
    end
  end

  defp identity_apply_superseded_result(session, live_revision, files) do
    %{
      session_key: session.session_key,
      outcome: "superseded",
      files: files,
      stamp: "not_committed",
      prompt_enqueue: "not_attempted",
      prompt_delivery: "not_started",
      reread: "unconfirmed",
      current_identity_revision: live_revision
    }
  end

  defp identity_apply_skipped_result(session) do
    %{
      session_key: session.session_key,
      outcome: "skipped",
      files: "not_updated",
      stamp: "not_attempted",
      prompt_enqueue: "not_required",
      prompt_delivery: "not_required",
      reread: "not_applicable"
    }
  end

  defp identity_apply_persist_result(db, session, snapshot, revision, files, reread_at) do
    result =
      try do
        DB.transaction(db, fn txn ->
          case Org.get_in_txn(txn, session.session_key) do
            %{state: "active"} = current
            when current.host == session.host and current.harness == session.harness and
                   current.archetype == session.archetype ->
              Org.set_identity_stamp_in_txn(
                txn,
                session.session_key,
                snapshot.revision,
                snapshot.render_contract,
                snapshot.guidance_digest
              )

              case Org.current_pointer_snapshot_in_txn(txn, session.session_key) do
                nil ->
                  %{
                    stamp: "committed",
                    enqueue: "not_required",
                    delivery: "not_required",
                    reread: "not_applicable"
                  }

                _pointer ->
                  notification =
                    identity_apply_prompt_record_in_txn(
                      txn,
                      session.session_key,
                      revision,
                      reread_at
                    )

                  Map.put(notification, :stamp, "committed")
              end

            _changed_or_retired ->
              %{lifecycle_changed: true}
          end
        end)
      catch
        :exit, reason -> {:unknown_commit, reason}
      end

    case result do
      {:ok, %{lifecycle_changed: true}} ->
        %{
          session_key: session.session_key,
          outcome: "partial",
          files: files,
          stamp: "not_committed",
          prompt_enqueue: "not_attempted",
          prompt_delivery: "not_started",
          reread: "unconfirmed",
          reason: "session lifecycle or placement changed during apply"
        }

      {:ok, persisted} ->
        outcome =
          if persisted.enqueue in [
               "not_required",
               "recorded_pending",
               "already_pending",
               "already_recorded"
             ],
             do: "applied",
             else: "partial"

        %{
          session_key: session.session_key,
          outcome: outcome,
          files: files,
          stamp: persisted.stamp,
          prompt_enqueue: persisted.enqueue,
          prompt_delivery: persisted.delivery,
          reread: persisted.reread,
          wake_id: persisted[:wake_id]
        }

      {:error, error} ->
        %{
          session_key: session.session_key,
          outcome: "partial",
          files: files,
          stamp: "not_committed",
          prompt_enqueue: "persistence_failed",
          prompt_delivery: "not_started",
          reread: "unconfirmed",
          reason: Exception.message(error)
        }

      {:unknown_commit, reason} ->
        %{
          session_key: session.session_key,
          outcome: "partial",
          files: files,
          stamp: "unknown",
          prompt_enqueue: "unknown",
          prompt_delivery: "unknown",
          reread: "unconfirmed",
          reason: "database transaction outcome unknown: #{inspect(reason)}"
        }
    end
  end

  defp identity_apply_prompt_record_in_txn(txn, session_key, revision, reread_at) do
    prompt = identity_apply_prompt(revision)

    case identity_apply_existing_prompt_in_txn(txn, session_key, prompt) do
      nil ->
        wake =
          Wakes.schedule_in_txn(txn, %{
            session_key: session_key,
            target_role: nil,
            origin: "process:tightbeam",
            prompt: prompt,
            due_at: reread_at,
            consumer: "prompt",
            target_gate: 1
          })

        Wakes.publish_change_in_txn(txn, "wake.scheduled", wake.wake_id)

        %{
          stamp: "committed",
          enqueue: "recorded_pending",
          delivery: "pending",
          reread: "unconfirmed",
          wake_id: wake.wake_id
        }

      existing ->
        existing
    end
  end

  # The reread prompt this revision already has for the session, if any. Reads
  # only, so it runs equally inside the stamp transaction and on a reader.
  defp identity_apply_existing_prompt_in_txn(txn, session_key, prompt) do
    existing_wakes =
      DB.Txn.q(
        txn,
        "SELECT wakeId,state FROM wakes WHERE sessionKey=?1 AND origin='process:tightbeam' AND consumer='prompt' AND #{Tightbeam.WakeMessages.prompt_sql()}=?2 AND state IN ('pending','fired') ORDER BY createdAt,wakeId",
        [session_key, prompt]
      )

    delivered =
      Enum.find_value(existing_wakes, fn [wake_id, _state] ->
        case NoticeBatcher.source_delivery_turns_in_txn(txn, wake_id) do
          [[_seq, status, _assignment_id] | _]
          when status in ["queued", "running", "delivered"] ->
            %{wake_id: wake_id, status: status}

          _ ->
            nil
        end
      end)

    pending =
      Enum.find(existing_wakes, fn [wake_id, state] ->
        state == "pending" or NoticeBatcher.pending?(txn, wake_id)
      end)

    cond do
      delivered ->
        %{
          stamp: "committed",
          enqueue: "already_recorded",
          delivery: delivered.status,
          reread: "unconfirmed",
          wake_id: delivered.wake_id
        }

      pending ->
        [wake_id, _state] = pending

        %{
          stamp: "committed",
          enqueue: "already_pending",
          delivery: "pending",
          reread: "unconfirmed",
          wake_id: wake_id
        }

      existing_wakes != [] ->
        # Delivery failure does not erase the notice. Recovery owns retries;
        # another apply pass must not create a second source for this revision.
        [[wake_id, _state] | _] = existing_wakes

        delivery =
          case NoticeBatcher.source_delivery_turns_in_txn(txn, wake_id) do
            [[_seq, status, _assignment_id] | _] -> status
            [] -> "pending"
          end

        %{
          stamp: "committed",
          enqueue: "already_recorded",
          delivery: delivery,
          reread: "unconfirmed",
          wake_id: wake_id
        }

      true ->
        nil
    end
  end

  defp identity_stamp_matches?(session, snapshot) do
    session.identity_revision == snapshot.revision and
      session.identity_render_contract == snapshot.render_contract and
      session.identity_guidance_digest == snapshot.guidance_digest
  end

  defp identity_apply_exception_result(session, error) do
    identity_apply_failure_result(session, Exception.message(error))
  end

  defp identity_apply_failure_result(session, reason) do
    %{
      session_key: session.session_key,
      outcome: "partial",
      files: "partial_or_unknown",
      stamp: "not_committed",
      prompt_enqueue: "not_attempted",
      prompt_delivery: "not_started",
      reread: "unconfirmed",
      reason: reason
    }
  end

  defp identity_apply_prompt(revision) do
    "Your Tightbeam-owned skill files changed to identity revision #{revision}.\n" <>
      "Re-read your Tightbeam skills before you continue work. This update does not\n" <>
      "reload your current model context."
  end

  defp turn_in_progress(sessions) do
    %{
      code: "turn_in_progress",
      message: "identity apply requires a turn boundary",
      sessions: sessions
    }
  end

  defp stamp_session_identity(db, session_key, snapshot) do
    Org.set_identity_stamp(
      db,
      session_key,
      snapshot.revision,
      snapshot.render_contract,
      snapshot.guidance_digest
    )
  end

  # A live adapter that fails for its own reasons still surfaces, but as this
  # verb's named refusal rather than as a raw JSON-RPC envelope from three layers
  # down. The general error-boundary seam is its own ticket; this is one call
  # site's error made legible.
  # Message text is fixed by the pre-diagnostic reason; carried evidence goes
  # to the response's `diagnostic`, never into this text.
  defp apply_failure(reason),
    do: selection_refusal_text(reason) || apply_failure_text(ErrorDiagnostic.classified(reason))

  defp selection_refusal_text(reason) do
    case selection_refusal(reason) do
      %{text: text} -> text
      nil -> nil
    end
  end

  defp selection_refusal_options(reason) do
    case selection_refusal(reason) do
      %{options: options} -> options
      nil -> nil
    end
  end

  defp selection_refusal(reason) do
    reason
    |> ErrorDiagnostic.of()
    |> selection_config_node()
    |> case do
      %{"reason" => raw} = node when is_map(raw) ->
        data = raw["data"] || %{}
        text = (is_map(data) && data["details"]) || raw["message"]

        if is_binary(text),
          do: %{text: text, options: node["offeredOptions"]},
          else: nil

      _ ->
        nil
    end
  end

  defp selection_config_node(%{"operation" => "session/set_config_option"} = node), do: node

  defp selection_config_node(node) when is_map(node) do
    selection_config_node(node["cause"]) || selection_config_node(node["reasonCause"])
  end

  defp selection_config_node(_), do: nil

  defp apply_failure_text(:model_unavailable),
    do: "the installed local client rejected the requested model as unsupported"

  defp apply_failure_text(:model_readback_unavailable),
    do: "the installed local client reported success but did not confirm the requested model"

  defp apply_failure_text({:model_apply_failed, reason}), do: apply_failure_text(reason)

  defp apply_failure_text({:adapter_unavailable, reason}),
    do:
      "the requested model is unsupported because the installed local client could not " <>
        "launch it: #{Adapter.failure_text(reason)}"

  defp apply_failure_text(:adapter_unavailable),
    do:
      "the requested model is unsupported because the installed local client could not launch it"

  defp apply_failure_text(%{"message" => message}) when is_binary(message), do: message
  defp apply_failure_text(reason), do: inspect(reason)

  defp accounts_result(config, db, %{action: action, account_id: id} = params)
       when is_binary(id) and id != "" do
    alias Tightbeam.ProviderAccounts

    if Map.get(config, :provider_accounts_enabled, false) do
      result =
        case action do
          "rename" ->
            if is_binary(params[:label]),
              do: ProviderAccounts.rename(db, id, params[:label]),
              else: {:error, :invalid_account_label}

          "enable" ->
            ProviderAccounts.set_enabled(db, id, true)

          "disable" ->
            ProviderAccounts.set_enabled(db, id, false)

          "remove" ->
            Tightbeam.Credentials.remove_account(
              config,
              id,
              Map.get(params, :delete_credential, false)
            )

          "use" ->
            use_provider_account(db, id, params[:revision])

          "verify" ->
            Tightbeam.Credentials.verify_account(config, ProviderAccounts.get(db, id))

          _ ->
            {:error, :invalid_account_action}
        end

      case result do
        {:ok, {:error, reason}} ->
          %{code: to_string(reason), message: Atom.to_string(reason) |> String.replace("_", " ")}

        {:error, reason} when is_atom(reason) ->
          %{code: to_string(reason), message: Atom.to_string(reason) |> String.replace("_", " ")}

        {:error, reason} ->
          Logger.warning(
            "account operation #{action} failed (#{ErrorDiagnostic.log_summary(:error, reason)})"
          )

          %{code: "account_operation_failed", message: "account operation failed"}

        {:ok, _} ->
          account = ProviderAccounts.get(db, id)

          if action in ["enable", "disable", "remove", "use"],
            do: ModelCatalog.account_changed(account["host"], account["harness"])

          %{account: Tightbeam.StateResources.provider_account(account)}

        {:verified, result} ->
          account = ProviderAccounts.get(db, id)
          ModelCatalog.account_changed(account["host"], account["harness"])
          %{account_id: id, verification: result}
      end
    else
      %{code: "provider_accounts_disabled", message: "provider account operations are disabled"}
    end
  end

  defp accounts_result(_config, _db, _params),
    do: %{code: "invalid_message", message: "account operation requires an account ID"}

  defp use_provider_account(db, id, revision) when is_integer(revision) and revision >= 0,
    do: Tightbeam.ProviderAccounts.use_account(db, id, revision)

  defp use_provider_account(db, id, nil) do
    alias Tightbeam.ProviderAccounts

    case ProviderAccounts.get(db, id) do
      %{"harness" => harness, "host" => host} ->
        serving = ProviderAccounts.serving(db, harness, host)
        ProviderAccounts.use_account(db, id, if(serving, do: serving["revision"], else: 0))

      nil ->
        {:error, :unknown_account}
    end
  end

  defp use_provider_account(_db, _id, _revision), do: {:error, :invalid_serving_revision}

  defp onboard_result(config, %{params: params} = call)
       when is_map_key(params, :account) or is_map_key(params, :label) do
    db = gateway_db(config)
    machine = params[:machine] || Placement.local_host_name()

    # Every harness signs its accounts in through its adapter. An older CLI may
    # still name Claude's native source; the sign-in is the same login home.
    with true <- Map.get(config, :provider_accounts_enabled, false),
         {provider, _ceremony} <- Harness.onboarding_provider(params[:provider]),
         module when not is_nil(module) <- Harness.account_module(provider),
         true <- params[:kind] in [nil, "subscription"],
         true <- params[:source] in [nil, "nativeCli"],
         true <- Map.has_key?(Placement.hosts(config.base_dir, db), machine) do
      phase = params[:phase]
      server = Tightbeam.Credentials.server(machine)

      account_onboard_phase(config, db, server, machine, provider, phase, params)
      |> with_owner_user_id(phase, db, call)
    else
      _ ->
        %{
          code: "invalid_message",
          message: "account-specific onboarding is unavailable for this request"
        }
    end
  end

  defp onboard_result(config, %{params: %{provider: command} = params} = call) do
    case Harness.onboarding_provider(command) do
      {provider, ceremony} ->
        recheck? = Tightbeam.Credentials.recheck_supported?(provider)

        case params[:phase] do
          "recheck" when recheck? ->
            machine = params[:machine] || Placement.local_host_name()

            if Map.has_key?(Placement.hosts(config.base_dir, gateway_db(config)), machine) do
              case Tightbeam.Credentials.recheck(provider, Tightbeam.Credentials.server(machine)) do
                :ok ->
                  %{ok: true, provider: provider, status: "verified"}

                {:error, {:credential_verification_unavailable, {reason, :refresh_token_present}}}
                when reason in [:credential_expired, :credential_expiry_unknown] ->
                  %{ok: true, provider: provider, status: "refresh_required"}

                {:error, reason} ->
                  onboard_failed(inspect(reason), reason, provider, machine, "recheck")
              end
            else
              %{code: "unknown_host", message: "unknown onboarding machine #{machine}"}
            end

          phase when phase in ["begin", "finish", "cancel"] ->
            onboard_result(config, call, provider, ceremony)

          _ ->
            %{
              code: "interactive_required",
              message:
                "run #{Tightbeam.Credentials.onboard_command(provider)} from a terminal on this machine"
            }
        end

      nil ->
        %{code: "invalid_message", message: "unsupported onboarding provider"}
    end
  end

  defp onboard_result(config, call, provider, ceremony) do
    %{provider: command, phase: phase} = params = call.params
    machine = params[:machine] || Placement.local_host_name()

    with true <- Map.has_key?(Placement.hosts(config.base_dir, gateway_db(config)), machine),
         {:ok, kind} <- Harness.onboarding_kind(ceremony, params[:kind]),
         :ok <- api_key_supported(provider, phase, kind),
         {:ok, source} <- Harness.onboarding_source(ceremony, phase, kind, params[:source]) do
      config
      |> onboard_phase(
        provider,
        phase,
        machine,
        kind,
        params[:lease_id],
        params[:reason],
        source
      )
      |> recheck_rate_limit_after_onboard(config, provider, machine)
      |> with_owner_user_id(phase, gateway_db(config), call)
    else
      false ->
        %{code: "unknown_host", message: "unknown onboarding machine #{machine}"}

      {:error, :api_key_only} ->
        %{
          code: "invalid_message",
          message: "#{command} requires credential kind apiKey; subscription is unsupported"
        }

      :error ->
        %{
          code: "invalid_message",
          message:
            "unknown credential kind #{inspect(params[:kind])}; expected apiKey or subscription"
        }

      {:error, :api_key_unsupported} ->
        %{
          code: "invalid_message",
          message:
            "#{command} takes no API key; run #{Tightbeam.Credentials.onboard_command(provider)} to sign in"
        }

      {:error, {:credential_source, message}} ->
        %{code: "invalid_message", message: message}

      {:error, :unknown_credential_source} ->
        %{
          code: "invalid_message",
          message: "unknown credential source #{inspect(params[:source])}"
        }
    end
  end

  defp account_onboard_phase(config, db, server, machine, provider, "begin", params) do
    provider_atom = provider
    harness = Tightbeam.Credentials.account_harness(provider_atom)

    with {:ok, account} <-
           Tightbeam.ProviderAccounts.onboarding_target(
             db,
             machine,
             Atom.to_string(provider),
             harness,
             params[:account],
             params[:label]
           ),
         {:ok, path, lease_id, sign_in} <-
           begin_account_sign_in(config, db, server, machine, provider_atom, account, params) do
      %{staging_path: path, lease_id: lease_id, sign_in: sign_in}
      |> Map.merge(%{
        provider: provider_atom,
        kind: "subscription",
        status: "ready",
        lease_ttl_ms: config.onboarding_lease_ms,
        account_id: account["id"]
      })
    else
      {:error, reason} -> onboard_failed(inspect(reason), reason, provider_atom, machine, "begin")
    end
  end

  # A new account's row is reserved before its sign-in can start. If the
  # sign-in cannot start, the reservation is released so the label is free.
  defp begin_account_sign_in(config, db, server, machine, provider, account, params) do
    with {:ok, path, lease_id} <-
           Tightbeam.Credentials.begin_account_onboard(provider, account, server, :login_home),
         {:ok, sign_in} <-
           account_sign_in(config, server, machine, provider, account, path, lease_id) do
      {:ok, path, lease_id, sign_in}
    else
      error ->
        if params[:account] == "new", do: Tightbeam.ProviderAccounts.remove(db, account["id"])
        error
    end
  end

  defp account_onboard_phase(config, _db, server, machine, provider, phase, params)
       when phase in ["finish", "cancel"] do
    provider_atom = provider

    result =
      case params do
        %{account: "acct_" <> _ = id, lease_id: lease_id} when is_binary(lease_id) ->
          if phase == "finish" do
            Tightbeam.Credentials.finish_account_onboard(
              provider_atom,
              id,
              lease_id,
              config,
              server,
              :login_home
            )
          else
            Tightbeam.Credentials.cancel_account_onboard(
              provider_atom,
              id,
              lease_id,
              server,
              :login_home
            )
          end

        _ ->
          {:error, :onboarding_lease_superseded}
      end

    case result do
      {:ok, data} ->
        ModelCatalog.account_changed(machine, Harness.account_module(provider_atom).wire_name())

        Map.merge(data, %{
          provider: provider_atom,
          status: "onboarded",
          account_id: params[:account]
        })

      :ok ->
        %{provider: provider_atom, status: "canceled", account_id: params[:account]}

      {:error, reason} ->
        onboard_failed(inspect(reason), reason, provider_atom, machine, phase)
    end
  end

  defp account_onboard_phase(_config, _db, _server, _machine, _provider, _phase, _params),
    do: %{
      code: "invalid_message",
      message: "account-specific onboarding needs begin, finish or cancel"
    }

  # The adapter names its vendor's own sign-in for the fresh login home. A
  # harness that cannot sign this home in releases the lease it was given.
  defp account_sign_in(config, server, machine, provider, account, path, lease_id) do
    with {:ok, sign_in} <-
           sign_in_step(config, machine, provider, path, fn ->
             Tightbeam.Credentials.cancel_account_onboard(
               provider,
               account["id"],
               lease_id,
               server,
               :login_home
             )
           end) do
      :ok =
        Tightbeam.Credentials.keep_account_sign_in(
          provider,
          account["id"],
          lease_id,
          sign_in,
          server
        )

      {:ok, sign_in}
    end
  end

  # The adapter names the sign-in step for a login home; a refused step
  # releases the lease.
  defp sign_in_step(config, machine, provider, path, cancel) do
    module = Harness.account_module(provider)

    result =
      with {:ok, target} <- Placement.account_target(config, machine) do
        module.account_sign_in(target, path, config: config)
      end

    case result do
      {:ok, sign_in} when is_map(sign_in) ->
        {:ok, sign_in}

      error ->
        _ = cancel.()

        case error do
          {:error, %{code: _} = refusal} -> {:error, refusal}
          {:error, reason} -> {:error, reason}
          _ -> {:error, :account_sign_in_unavailable}
        end
    end
  end

  # A harness without an API-key step takes no API key.
  defp api_key_supported(provider, "begin", :api_key) do
    module = Harness.account_module(provider)

    if is_nil(module) or Harness.api_key_sign_in?(module),
      do: :ok,
      else: {:error, :api_key_unsupported}
  end

  defp api_key_supported(_provider, _phase, _kind), do: :ok

  # A subscription staged into the gateway's own directory signs in through the
  # adapter's sign-in step too; an API key is banked by the CLI's key ceremony.
  defp staged_sign_in(config, machine, provider, :subscription, path, lease_id, server) do
    if Harness.account_module(provider) do
      with {:ok, sign_in} <-
             sign_in_step(config, machine, provider, path, fn ->
               Tightbeam.Credentials.cancel_onboard(provider, lease_id, nil, server)
             end) do
        {:ok, path, lease_id, sign_in}
      end
    else
      {:ok, path, lease_id}
    end
  end

  # An API key is staged the way the harness adapter names.
  defp staged_sign_in(config, machine, provider, :api_key, path, lease_id, server) do
    module = Harness.account_module(provider)

    if module && Harness.api_key_sign_in?(module) do
      result =
        with {:ok, target} <- Placement.account_target(config, machine) do
          module.api_key_sign_in(target, path, config: config)
        end

      case result do
        {:ok, step} when is_map(step) ->
          {:ok, path, lease_id, step}

        error ->
          _ = Tightbeam.Credentials.cancel_onboard(provider, lease_id, nil, server)

          case error do
            {:error, reason} -> {:error, reason}
            _ -> {:error, :api_key_sign_in_unavailable}
          end
      end
    else
      {:ok, path, lease_id}
    end
  end

  defp staged_sign_in(_config, _machine, _provider, _kind, path, lease_id, _server),
    do: {:ok, path, lease_id}

  defp recheck_rate_limit_after_onboard(
         %{status: "onboarded"} = result,
         config,
         provider,
         machine
       ) do
    db = gateway_db(config)

    {:ok, kind} = Harness.onboarding_kind(nil, result[:credential_kind])

    if managed_shared_login?(config, db, provider, machine, to_string(kind)) do
      account =
        Tightbeam.ProviderAccounts.for_slot(
          db,
          machine,
          Tightbeam.Credentials.account_harness(provider),
          "shared"
        )

      Tightbeam.HarnessHealth.RecoverySchedule.sign_in_renewed(db, account)
    else
      recheck_legacy_rate_limit(db, provider, machine)
    end

    result
  end

  defp recheck_rate_limit_after_onboard(result, _config, _provider, _machine), do: result

  defp managed_shared_login?(config, db, provider, machine, kind) do
    Map.get(config, :provider_accounts_enabled, false) and
      is_binary(Tightbeam.Credentials.account_harness(provider)) and
      match?(
        %{"kind" => ^kind, "loginState" => "signed_in"},
        Tightbeam.ProviderAccounts.for_slot(
          db,
          machine,
          Tightbeam.Credentials.account_harness(provider),
          "shared"
        )
      )
  end

  defp recheck_legacy_rate_limit(db, provider, machine) do
    case Tightbeam.HarnessHealth.RecoverySchedule.credential_changed(db, provider, machine) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "rate-limit recovery recheck after credential change failed: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp onboard_phase(
         config,
         provider,
         "begin",
         machine,
         kind,
         _lease_id,
         _reason,
         source
       )
       when source in [:interactive, :login_home] do
    server = Tightbeam.Credentials.server(machine)

    result =
      if source == :login_home do
        with {:ok, path, lease_id} <-
               Tightbeam.Credentials.begin_login_home_onboard(server, provider),
             {:ok, sign_in} <-
               sign_in_step(config, machine, provider, path, fn ->
                 Tightbeam.Credentials.cancel_onboard(
                   provider,
                   lease_id,
                   nil,
                   server,
                   :login_home
                 )
               end),
             :ok <- Tightbeam.Credentials.keep_sign_in(provider, lease_id, sign_in, server) do
          {:ok, path, lease_id, sign_in}
        end
      else
        with {:ok, path, lease_id} <- Tightbeam.Credentials.begin_onboard(provider, server) do
          staged_sign_in(config, machine, provider, kind, path, lease_id, server)
        end
      end

    case onboarding_stage(result) do
      {:ok, stage} ->
        # The lease TTL rides the reply so the CLI's ceremony watchdog and the
        # server's lease are one fact with one home. A matching constant in the
        # Rust CLI would drift from `production_config` the first time either is
        # tuned, and the CLI cannot read `production_config` itself.
        #
        # `kind` is echoed, not consumed: a LEASE carries no opinion about what
        # will be banked into it (`Credentials.finish_onboard/4`). It is here so
        # a gateway log shows which ceremony an operator started — in the WIRE
        # spelling (`wire_credential_kind/1`), like every other surface: the
        # camelizer rewrites keys, not atom values, so a bare `kind` put the
        # store's "api_key" on a wire whose contract says "apiKey".
        Map.merge(stage, %{
          provider: provider,
          kind: wire_credential_kind(kind),
          status: "ready",
          lease_ttl_ms: config.onboarding_lease_ms
        })

      {:error, reason} ->
        onboard_failed(inspect(reason), reason, provider, machine, "begin")
    end
  end

  defp onboard_phase(
         config,
         provider,
         "begin",
         machine,
         kind,
         _lease_id,
         _reason,
         :daemon_credential
       ) do
    case Tightbeam.Credentials.begin_daemon_onboard(
           provider,
           Tightbeam.Credentials.server(machine)
         ) do
      {:ok, lease_id} ->
        %{
          provider: provider,
          kind: wire_credential_kind(kind),
          status: "ready",
          lease_id: lease_id,
          lease_ttl_ms: config.onboarding_lease_ms
        }

      {:error, reason} ->
        onboard_failed(inspect(reason), reason, provider, machine, "begin_daemon")
    end
  end

  defp onboard_phase(
         config,
         provider,
         "finish",
         machine,
         kind,
         lease_id,
         _reason,
         source
       ) do
    server = Tightbeam.Credentials.server(machine)

    result =
      if source == :login_home,
        do: Tightbeam.Credentials.finish_login_home_onboard(config, provider, lease_id, server),
        else: Tightbeam.Credentials.finish_onboard(provider, kind, lease_id, server)

    case result do
      :ok ->
        # The result the CLI prints. It names the kind that was banked, so a
        # successful ceremony says which of the two it installed rather than
        # leaving the operator to go read the store — in the WIRE spelling
        # (`wire_credential_kind/1`), like every other surface: the camelizer
        # rewrites keys, not atom values, so a bare `kind` here put the store's
        # "api_key" on a wire whose contract says "apiKey".
        %{provider: provider, credential_kind: wire_credential_kind(kind), status: "onboarded"}

      {:error, reason} ->
        onboard_failed(
          "#{provider} #{kind} credential on #{machine}: #{inspect(reason)}",
          reason,
          provider,
          machine,
          "finish"
        )
    end
  end

  defp onboard_phase(
         _config,
         provider,
         "cancel",
         machine,
         _kind,
         lease_id,
         reason,
         source
       ) do
    # The store records only the classified failure it acts on; the caller's
    # own reason is kept here instead of vanishing at the classification.
    if is_binary(reason) do
      Logger.info(
        "onboarding cancel for #{provider} on #{machine}: #{ErrorDiagnostic.redact_text(reason)}"
      )
    end

    case Tightbeam.Credentials.cancel_onboard(
           provider,
           lease_id,
           onboarding_failure(reason),
           Tightbeam.Credentials.server(machine),
           onboarding_mode(source)
         ) do
      :ok ->
        %{provider: provider, status: "canceled"}

      {:error, failure} ->
        onboard_failed(inspect(failure), failure, provider, machine, "cancel",
          cancel_reason: reason
        )
    end
  end

  # Credential failures share one public code; cleanup has its own code because
  # it establishes no credential rejection. The phase and the native
  # reason ride in the diagnostic so they stay distinguishable. The message is
  # built from `inspect(reason)`, so its secret material is masked like the
  # diagnostic's.
  defp onboard_failed(message, reason, provider, machine, phase, facts \\ [])

  defp onboard_failed(
         message,
         {:credential_cleanup_failed, _} = reason,
         provider,
         machine,
         phase,
         facts
       ) do
    recovery =
      "Allow the recorded harness process group to exit, then retry onboarding. " <>
        "If it remains, inspect it with session-diagnose before operator cleanup; " <>
        "do not signal an unverified process group."

    ErrorDiagnostic.put(
      %{
        code: "onboarding_cleanup_failed",
        message:
          "Harness cleanup failed; credential validity is unverified. " <>
            ErrorDiagnostic.redact_text(message) <> ". " <> recovery,
        recovery: recovery
      },
      ErrorDiagnostic.new(
        "cleanup",
        [
          operation: "onboard",
          phase: phase,
          provider: provider,
          machine: machine,
          reason: reason,
          credential_validity: "unverified"
        ] ++ facts
      )
    )
  end

  # An adapter refuses a sign-in step with a code and an explanation.
  defp onboard_failed(
         _message,
         %{code: code, message: explanation},
         provider,
         machine,
         phase,
         facts
       )
       when is_binary(code) and is_binary(explanation) do
    onboard_failed(code <> ": " <> explanation, code, provider, machine, phase, facts)
  end

  defp onboard_failed(message, reason, provider, machine, phase, facts) do
    ErrorDiagnostic.put(
      %{code: "needs_onboarding", message: ErrorDiagnostic.redact_text(message)},
      ErrorDiagnostic.with_facts(
        reason,
        [operation: "onboard", phase: phase, provider: provider, machine: machine] ++ facts
      )
    )
  end

  # The begin reply carries the OWNER user id so the CLI can wake THAT user with the
  # sign-in URL+code the ceremony is about to surface. An onboarding run
  # in a session no operator watches must deliver its URL+code out of band, and the
  # gateway is the only party that knows whose org this is. Added ONLY to the begin
  # "ready" reply; finish/cancel and every error map pass through untouched.
  # Session ownership follows the authenticated principal, including process origins.
  # Direct processes provide the notification owner as ordinary request data.
  defp with_owner_user_id(%{status: "ready"} = reply, "begin", db, call) do
    case onboarding_caller(db, call) do
      %{owner_user_id: owner} when is_binary(owner) ->
        Map.put(reply, :owner_user_id, owner)

      _ ->
        reply
    end
  end

  defp with_owner_user_id(reply, _phase, _db, _origin), do: reply

  defp onboarding_failure("unsupported_no_subscription"), do: :unsupported_no_subscription
  defp onboarding_failure(_reason), do: nil

  # Released CLIs read the login-home sign-in program from `claudeExecutable`.
  defp onboarding_stage({:ok, path, lease_id, %{"argv" => [program | _]} = sign_in}),
    do:
      {:ok,
       %{staging_path: path, lease_id: lease_id, sign_in: sign_in, claude_executable: program}}

  defp onboarding_stage({:ok, path, lease_id, sign_in}),
    do: {:ok, %{staging_path: path, lease_id: lease_id, sign_in: sign_in}}

  defp onboarding_stage({:ok, path, lease_id}),
    do: {:ok, %{staging_path: path, lease_id: lease_id}}

  defp onboarding_stage({:error, _} = error), do: error

  defp onboarding_mode(:login_home), do: :login_home
  defp onboarding_mode(_), do: :staged_file

  defp onboarding_caller(_db, %{principal: {:user, owner}})
       when is_binary(owner) and owner != "",
       do: %{owner_user_id: owner, caller_session: nil}

  defp onboarding_caller(db, %{principal: {:session, _session_key}} = call),
    do: principal_caller(db, call)

  defp onboarding_caller(db, %{principal: {:process, _}} = call),
    do: creation_caller(db, call)

  # Agent requests use the session principal fixed by Router authentication;
  # re-resolving an origin role here could bind a different session. Process
  # principals must not inherit an owner from a user-looking origin.
  defp onboarding_caller(_db, %{principal: nil, origin: "user:" <> owner})
       when owner != "",
       do: %{owner_user_id: owner, caller_session: nil}

  defp onboarding_caller(_db, _call), do: nil

  defp role_bind_result(db, call) do
    name = call.params[:name]
    session_key = call.params[:session_key]

    with role when not is_nil(role) <- Roles.get(db, name),
         {:ok, caller} <- caller_for_role_mutation(db, call),
         :ok <- role_mutation_allowed(db, caller, call.origin, role),
         :ok <- binding_owner_allowed(db, call.origin, role, session_key),
         :ok <- Roles.bind_with_firehose(db, name, session_key, call) do
      %{role: Roles.get(db, name)}
    else
      nil -> %{code: "unknown_role", message: "unknown role: #{name}"}
      {:error, error} -> error
    end
  end

  defp role_rm_result(db, call) do
    name = call.params[:name]

    with role when not is_nil(role) <- Roles.get(db, name),
         {:ok, caller} <- caller_for_role_mutation(db, call),
         :ok <- role_mutation_allowed(db, caller, call.origin, role),
         :ok <- Roles.rm_with_firehose(db, name, call) do
      %{removed: name}
    else
      nil -> %{code: "unknown_role", message: "unknown role: #{name}"}
      {:error, error} -> error
    end
  end

  defp read_marker_result(db, call, operation) do
    scope_key = call.params[:scope_key]
    marker = if operation == :clear, do: nil, else: call.params[:marker]

    with true <- is_binary(scope_key) and scope_key != "",
         true <- operation == :clear or valid_read_marker?(marker),
         %{owner_user_id: user_id} when is_binary(user_id) <- principal_caller(db, call) do
      case Tightbeam.ReadMarkers.set(db, user_id, scope_key, marker,
             expected?: Map.has_key?(call.params, :expected_current),
             expected: call.params[:expected_current],
             firehose_call: call
           ) do
        {:error, error} ->
          error

        {:ok, changed, row} ->
          %{changed: changed, read_marker: row, user_id: user_id}
      end
    else
      false ->
        %{code: "invalid", message: "scopeKey and a row-id or timestamp marker are required"}

      _ ->
        %{code: "unknown_caller"}
    end
  end

  defp subtree_guidance_result(db, call, operation) do
    caller_key =
      case principal_caller(db, call) do
        %{caller_session: %{session_key: key}} -> key
        _ -> nil
      end

    subject = if operation == :show, do: call.params[:session_key] || caller_key, else: caller_key

    case {operation, subject} do
      {:show, nil} ->
        %{
          code: "no_caller_session",
          message:
            "no_caller_session rule: subtree guidance belongs to a session; " <>
              "name one with --session or call as an agent session"
        }

      {_write, nil} ->
        %{
          code: "no_caller_session",
          message:
            "no_caller_session rule: subtree guidance is written by the session " <>
              "it belongs to; call as an agent session"
        }

      {:set, writer} ->
        unwrap_subtree_guidance(
          Tightbeam.SubtreeGuidance.set(
            db,
            writer,
            call.params[:name],
            call.params[:archetypes],
            call.params[:text]
          )
        )

      {:withdraw, writer} ->
        unwrap_subtree_guidance(
          Tightbeam.SubtreeGuidance.withdraw(db, writer, call.params[:name])
        )

      {:show, session_key} ->
        unwrap_subtree_guidance(Tightbeam.SubtreeGuidance.show(db, session_key))
    end
  end

  defp unwrap_subtree_guidance({:ok, result}), do: result
  defp unwrap_subtree_guidance({:error, error}), do: error

  defp valid_read_marker?(marker) when is_integer(marker), do: marker >= 0
  defp valid_read_marker?(marker) when is_binary(marker), do: marker != ""
  defp valid_read_marker?(_marker), do: false

  defp role_list_result(db) do
    roles =
      Enum.map(Roles.list_with_parents(db), fn role ->
        Map.put(role, :fallback_target, Org.personal_session_key(role.owner_user_id))
      end)

    %{roles: roles}
  end

  defp role_mutation_allowed(_db, _caller, _origin, _role), do: :ok

  defp caller_for_role_mutation(db, call) do
    case principal_caller(db, call) do
      nil -> {:error, %{code: "unknown_caller", message: "unknown caller"}}
      caller -> {:ok, caller}
    end
  end

  defp binding_owner_allowed(db, _origin, _role, session_key) do
    case Org.get(db, session_key) do
      %{state: "active"} ->
        :ok

      _ ->
        {:error, %{code: "unknown_session", message: "unknown active session: #{session_key}"}}
    end
  end

  defp creation_binding_allowed(_db, _origin, _owner_user_id, nil), do: :ok

  defp creation_binding_allowed(db, origin, owner_user_id, session_key) do
    binding_owner_allowed(db, origin, %{owner_user_id: owner_user_id}, session_key)
  end

  # Direct processes have no session or derived owner. Creates that need an
  # owner take explicit user data; their actor remains the process.
  defp resolve_caller(_db, "user:" <> user_id), do: %{owner_user_id: user_id, caller_session: nil}

  defp resolve_caller(_db, "process:" <> name) when name != "",
    do: %{owner_user_id: nil, caller_session: nil}

  defp resolve_caller(db, "agent:" <> role) do
    with {:ok, session_key, false} <- Tightbeam.Origin.resolve_agent(db, role),
         %{state: "active"} = caller <- Org.get(db, session_key) do
      %{owner_user_id: caller.owner_user_id, caller_session: caller}
    else
      _ -> nil
    end
  end

  defp resolve_caller(_db, _origin), do: nil

  # Session credentials have the same owner/admin authority as user clients.
  defp work_block_authority?(db, call, scope) do
    with true <- is_binary(scope) and scope != "",
         %{owner_user_id: owner} <- Org.get(db, scope) do
      case call[:principal] do
        {:user, user_id} ->
          user_id == owner or match?(%{is_admin: true}, Devices.user(db, user_id))

        {:process, _} ->
          true

        {:session, _caller_key} ->
          caller = principal_caller(db, call)
          caller.owner_user_id == owner or admin_caller?(db, call)

        _ ->
          false
      end
    else
      _ -> false
    end
  end

  defp admin_origin?(db, origin) do
    case resolve_caller(db, origin) do
      %{owner_user_id: user_id} -> match?(%{is_admin: true}, Devices.user(db, user_id))
      _ -> false
    end
  end

  require Tightbeam.HolderProdConfig

  defp config_result(config, db, %{
         params: %{setting: "account-switching", action: action} = params
       })
       when action in ["get", "set"] do
    supported = Enum.map(Harness.all(), & &1.wire_name())

    selected = if params[:harness], do: [params.harness], else: supported

    cond do
      not Map.get(config, :provider_accounts_enabled, false) ->
        %{code: "provider_accounts_disabled", message: "provider account operations are disabled"}

      Enum.any?(selected, &(&1 not in supported)) ->
        %{code: "invalid_harness", message: "unknown harness for account switching"}

      action == "set" and params[:value] not in ["on", "off"] ->
        %{code: "invalid_value", message: "account switching takes on or off"}

      true ->
        account_switching_setting(db, selected, action, params[:value])
    end
  end

  defp config_result(_config, db, call), do: config_result(db, call)

  defp account_switching_setting(db, harnesses, "get", _) do
    value =
      Map.new(harnesses, fn harness ->
        key = Tightbeam.ProviderAccounts.switching_setting_key(harness)
        {harness, Org.get_setting(db, key) || "off"}
      end)

    %{setting: "account-switching", value: value}
  end

  defp account_switching_setting(db, harnesses, "set", value) do
    {:ok, changes} =
      DB.transaction(db, fn txn ->
        Enum.map(harnesses, fn harness ->
          key = Tightbeam.ProviderAccounts.switching_setting_key(harness)

          changed? =
            Tightbeam.ProviderAccounts.set_switching_in_txn(txn, harness, value, true) == :changed

          if changed? do
            projection = StateResources.query_config(txn, key)

            Tightbeam.Firehose.Publisher.committed_in_txn(txn, "config.updated", projection, %{
              "key" => key
            })
          end

          {harness, changed?}
        end)
      end)

    result = %{setting: "account-switching", value: Map.new(harnesses, &{&1, value})}

    warnings =
      for {harness, true} <- changes, value == "on" do
        %{
          code: "provider_agreement",
          message:
            "Check your agreement with the #{String.capitalize(harness)} provider " <>
              "to see whether it allows switching between accounts."
        }
      end

    if warnings == [], do: result, else: Map.put(result, :warnings, warnings)
  end

  defp config_result(db, %{params: %{action: "get", setting: "default-archetype"}}) do
    item = StateResources.query_config(db, "default-archetype")

    %{
      setting: "default-archetype",
      value: Org.get_setting(db, "default-archetype") || "default",
      config: item && StateResources.config(item)
    }
  end

  defp config_result(
         db,
         %{
           params: %{
             action: "set",
             setting: "default-archetype",
             value: archetype_name
           }
         } = call
       ) do
    case Archetypes.resolve(archetype_name) do
      {:ok, archetype} ->
        case DB.transaction(db, fn txn ->
               result = Org.put_setting_projected_in_txn(txn, "default-archetype", archetype.name)

               Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)

               if result.changed do
                 Tightbeam.Firehose.Publisher.committed_in_txn(
                   txn,
                   "config.updated",
                   result.projection,
                   %{"key" => "default-archetype"}
                 )
               end

               result
             end) do
          {:ok, result} ->
            %{
              setting: "default-archetype",
              value: archetype.name,
              config: StateResources.config(result.projection),
              changed: result.changed
            }

          {:error, %DB.ReferenceFenceError{archetypes: names}} ->
            %{
              code: "archetype_release_in_progress",
              message: "cannot set default-archetype while releasing #{Enum.join(names, ", ")}"
            }

          {:error, error} ->
            raise error
        end

      {:error, error} ->
        error
    end
  end

  defp config_result(db, %{params: %{action: "get", setting: "default-priority"}}) do
    item = StateResources.query_config(db, "default-priority")

    %{
      setting: "default-priority",
      value: parse_default_priority(Org.get_setting(db, "default-priority")),
      config: item && StateResources.config(item)
    }
  end

  defp config_result(
         db,
         %{params: %{action: "set", setting: "default-priority", value: priority}} = call
       ) do
    if is_integer(priority) and priority in 0..8 do
      value = Integer.to_string(priority)

      case DB.transaction(db, fn txn ->
             previous_value =
               case DB.Txn.q(txn, "SELECT value FROM org_settings WHERE key = ?1", [
                      "default-priority"
                    ]) do
                 [[stored]] -> stored
                 [] -> nil
               end

             :ok = Org.put_setting_in_txn(txn, "default-priority", value)

             result = %{
               changed: previous_value != value,
               projection: StateResources.query_config(txn, "default-priority")
             }

             Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)

             if result.changed do
               Tightbeam.Firehose.Publisher.committed_in_txn(
                 txn,
                 "config.updated",
                 result.projection,
                 %{"key" => "default-priority"}
               )
             end

             result
           end) do
        {:ok, result} ->
          %{
            setting: "default-priority",
            value: priority,
            changed: result.changed,
            config: StateResources.config(result.projection)
          }

        {:error, error} ->
          raise error
      end
    else
      %{code: "invalid_priority", message: "priority must be an integer from 0 through 8"}
    end
  end

  defp config_result(db, %{params: %{action: "get", setting: key}})
       when Tightbeam.HolderProdConfig.is_setting(key) do
    {:ok, result} =
      DB.read_transaction(db, fn txn ->
        txn |> Tightbeam.HolderProdConfig.effective() |> Map.fetch!(key)
      end)

    Map.put(result, :setting, key)
  end

  defp config_result(db, %{params: %{action: "set", setting: key, value: value}} = call)
       when Tightbeam.HolderProdConfig.is_setting(key) do
    case Tightbeam.HolderProdConfig.validate(key, value) do
      :ok ->
        {:ok, result} =
          DB.transaction(db, fn txn ->
            result = Org.put_setting_projected_in_txn(txn, key, to_string(value))

            Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)

            if result.changed do
              Tightbeam.HolderProd.Scheduler.changed_in_txn(txn, key, value)

              Tightbeam.Firehose.Publisher.committed_in_txn(
                txn,
                "config.updated",
                result.projection,
                %{"key" => key}
              )
            end

            result
          end)

        %{
          setting: key,
          value: value,
          source: "persisted",
          changed: result.changed,
          config: StateResources.config(result.projection)
        }

      {:error, message} ->
        %{code: "invalid", message: message}
    end
  end

  defp config_result(_db, _call) do
    %{
      code: "invalid",
      message:
        "config supports get/set default-archetype, default-priority, holder-prod-hourly-cap, " <>
          "holder-prod-mode, holder-prod-quiet-minutes, holder-prod-scan-interval-seconds, " <>
          "or holder-prod-per-scan-cap"
    }
  end

  defp parse_default_priority(nil), do: 4
  defp parse_default_priority(value), do: String.to_integer(value)

  defp admin_handler(db, fun) do
    fn call ->
      if admin_caller?(db, call),
        do: fun.(call.params),
        else: %{code: "forbidden", message: "admin required"}
    end
  end

  defp admin_call_handler(db, fun) do
    fn call ->
      if admin_caller?(db, call),
        do: fun.(call),
        else: %{code: "forbidden", message: "admin required"}
    end
  end

  defp identity_mutation_handler(config, db, fun) do
    admin_call_handler(db, fn call ->
      invocation_id = Map.get(call, :invocation_id, "identity-" <> Tightbeam.Id.uuid4())
      call = Map.put(call, :invocation_id, invocation_id)

      case AdminProjection.identity_publication_marker_by_invocation(db, invocation_id) do
        nil ->
          try do
            fun.(call)
          rescue
            error in Tightbeam.Identity.IncludeError ->
              denial = %{
                code: "identity_include_invalid",
                message: Exception.message(error),
                diagnostic: Tightbeam.Identity.IncludeError.diagnostic(error)
              }

              {:ok, marker} =
                AdminProjection.deny_identity_validation(
                  db,
                  invocation_id,
                  error.expected_prior || "none",
                  error.tree_fingerprint || String.duplicate("0", 64),
                  call.origin,
                  Atom.to_string(error.cause),
                  denial
                )

              identity_denial_result(marker)
          end

        %{state: "accepted"} = marker ->
          accepted_without_state(db, call)

          result = %{state: "published", live_revision: marker.candidate_revision}

          if call.verb == "unlearn" do
            complete_identity_unlearn_cleanup(db, call.params.name, result)
          else
            result
          end

        %{state: "denied"} = marker ->
          identity_denial_result(marker)

        %{state: "pending"} = marker ->
          replay_identity_publication(config, db, call, marker)
      end
    end)
  end

  defp replay_identity_publication(config, db, %{verb: "unlearn"} = call, marker) do
    name = call.params.name

    archetypes = Identity.bundle_archetype_names_at!(config.base_dir, marker.expected_prior, name)

    candidate = identity_candidate_from_marker(marker)

    result =
      release_identity_unlearn(config, db, call, name, archetypes, fn ->
        candidate
      end)

    complete_identity_unlearn_cleanup(db, name, result)
  end

  defp replay_identity_publication(config, db, call, marker) do
    publish_identity_candidate(
      config,
      db,
      call,
      identity_candidate_from_marker(marker),
      %{state: "published"}
    )
  end

  defp identity_candidate_from_marker(marker) do
    %{
      expected_prior: marker.expected_prior,
      candidate_revision: marker.candidate_revision,
      tree_fingerprint: marker.tree_fingerprint
    }
  end

  defp identity_denial_result(marker) do
    %{code: marker.denial_code || marker.cause || "identity_publication_denied"}
    |> put_present(:message, marker.denial_message)
    |> put_present(:expected, marker.denial_expected)
    |> put_present(:actual, marker.denial_actual)
    |> ErrorDiagnostic.put(include_denial_diagnostic(marker))
  end

  # Legacy include-refusal rows predate the structured diagnostic column. They
  # replay only the cause, fingerprint and expected prior that those rows stored;
  # the "none" and all-zero values are unknown placeholders, not facts.
  @unknown_fingerprint String.duplicate("0", 64)
  defp include_denial_diagnostic(%{denial_code: "identity_include_invalid"} = marker) do
    case marker.denial_diagnostic do
      %{"kind" => "denial"} = diagnostic ->
        diagnostic

      nil ->
        legacy_include_denial_diagnostic(marker)
    end
  end

  defp include_denial_diagnostic(_marker), do: nil

  # Pre-amendment rows can replay only facts they actually persisted. Missing
  # include location and chain fields stay absent; no message parsing/backfill.
  defp legacy_include_denial_diagnostic(marker) do
    details =
      %{"cause" => marker.cause}
      |> put_known("treeFingerprint", marker.tree_fingerprint, @unknown_fingerprint)
      |> put_known("expectedPrior", marker.expected_prior, "none")

    ErrorDiagnostic.new("denial", details: {:node, details})
  end

  defp put_known(map, _key, placeholder, placeholder), do: map
  defp put_known(map, _key, nil, _placeholder), do: map
  defp put_known(map, key, value, _placeholder), do: Map.put(map, key, value)

  defp put_present(result, _key, nil), do: result
  defp put_present(result, key, value), do: Map.put(result, key, value)

  defp notify_session(config, db, session_key, prompt) do
    deliver_prompt(session_key, "process:tightbeam", prompt,
      db: db,
      sender: "process:tightbeam",
      lane_manager: config[:lane_manager] || Tightbeam.LaneManager
    )
  end

  defp override_skill_names(nil), do: []
  defp override_skill_names(overrides), do: Map.get(overrides, "skills_add", [])

  defp carry_pinned_overrides(_base_dir, identity_name, identity_name, _overrides), do: :ok
  defp carry_pinned_overrides(_base_dir, _old_identity, _new_identity, nil), do: :ok

  defp carry_pinned_overrides(base_dir, old_identity, new_identity, overrides) do
    Enum.each(override_skill_names(overrides), fn skill ->
      source = Path.join([base_dir, "identity", "pinned", old_identity, skill])

      if File.exists?(source) do
        destination = Path.join([base_dir, "identity", "pinned", new_identity, skill])
        File.rm_rf!(destination)
        File.mkdir_p!(Path.dirname(destination))
        File.cp_r!(source, destination)
      end
    end)

    :ok
  end

  defp session_mutation_allowed(db, origin, _session) do
    case resolve_caller(db, origin) do
      nil -> {:error, %{code: "unknown_caller", message: "unknown caller"}}
      %{} -> :ok
    end
  end

  defp inspect_result(config, db, call) do
    case principal_caller(db, call) do
      nil ->
        %{code: "unknown_caller"}

      caller ->
        sessions =
          if is_nil(caller.owner_user_id),
            do: Org.list_all(db),
            else: Org.list_for_user(db, caller.owner_user_id, false)

        session_keys = Enum.map(sessions, & &1.session_key)
        keys = MapSet.new(session_keys)
        associations = SessionPoAssociations.get_many(db, session_keys)
        fyis = Tightbeam.RecordFyis.list_many(db, "session", session_keys)
        accounts = Tightbeam.SessionAccountPins.accounts(db, session_keys)

        wakes =
          Wakes.list_pending(db)
          |> Enum.filter(&MapSet.member?(keys, &1.session_key))
          |> inspect_wakes(db)

        {models, partial} = picker_catalog(config.base_dir, gateway_db(config))

        # Discovery beats documentation: the org's SHAPE — what archetypes
        # exist (and their WHERE), what hosts are known, what model refs are
        # valid — is not a secret from its members. Without this, agents
        # guess (and guess model names wrong).
        org_shape = %{
          archetypes:
            Enum.map(Archetypes.names(), fn name ->
              a = Archetypes.get(name)

              %{
                name: a.name,
                where: a.where,
                defaults: wire_defaults(a.defaults),
                modelPreferences: Enum.map(a.model_preferences, &wire_preference/1)
              }
            end),
          hosts:
            config.base_dir |> Placement.hosts(gateway_db(config)) |> Map.keys() |> Enum.sort()
        }

        result =
          %{
            sessions: Enum.map(sessions, &inspect_session(&1, associations, fyis, accounts)),
            wakes: wakes,
            recurring_wakes:
              db
              |> Tightbeam.CronWake.list_active()
              |> Enum.filter(fn wake ->
                MapSet.member?(keys, wake.session_key) or Wakes.sent_by?(wake, call[:principal])
              end)
              |> Enum.map(&Map.drop(&1, [:origin, :creator_session_key])),
            roles: role_list_result(db).roles,
            archetypes: org_shape.archetypes,
            hosts: org_shape.hosts,
            models: models
          }
          |> maybe_put(:modelCatalogPartial, partial)

        result =
          if admin_caller?(db, call) do
            pending =
              Devices.list_pending(db)
              |> Enum.map(&Map.take(&1, [:device_id, :claimed_name, :user_id, :platform, :model]))

            Map.put(result, :pending_devices, pending)
          else
            result
          end

        maybe_put_inspected_batch(result, db, call, caller)
    end
  end

  defp inspect_wakes(wakes, db) do
    refs = NoticeBatcher.source_refs_many(db, Enum.map(wakes, & &1.wake_id))

    Enum.map(wakes, fn wake ->
      case Map.get(refs, wake.wake_id, []) do
        [] -> wake
        batch_refs -> Map.put(wake, :batch_refs, batch_refs)
      end
    end)
  end

  defp maybe_put_inspected_batch(result, db, call, caller) do
    case call.params[:batch_id] do
      batch_id when is_binary(batch_id) and batch_id != "" ->
        principal = inspect_principal(call, caller)

        sources =
          NoticeBatcher.read_batch_sources(db, batch_id, principal)
          |> Enum.map(fn source ->
            if caller.owner_user_id == nil,
              do: Map.take(source, [:wake_id, :session_key, :due_at, :prompt]),
              else: source
          end)
          |> inspect_wakes(db)

        result
        |> Map.put(:wakes, Enum.uniq_by(result.wakes ++ sources, & &1.wake_id))
        |> Map.put(:batch, NoticeBatcher.read_batch(db, batch_id, principal))

      _ ->
        result
    end
  end

  defp inspect_principal(%{principal: {kind, id} = principal}, _caller)
       when kind in [:user, :session, :process] and is_binary(id) and id != "",
       do: principal

  defp inspect_principal(%{origin: "user:" <> user_id}, _caller), do: {:user, user_id}

  defp inspect_principal(%{origin: "process:" <> process_id}, _caller),
    do: {:process, process_id}

  defp inspect_principal(_call, %{caller_session: %{session_key: session_key}}),
    do: {:session, session_key}

  defp inspect_principal(_call, _caller), do: nil

  defp facts_read_result(db, call) do
    p = call.params

    cond do
      not (is_binary(p[:kind]) and p.kind != "") ->
        %{code: "invalid", message: "facts-read requires a kind"}

      not (is_nil(p[:scope]) or (is_binary(p.scope) and p.scope != "")) ->
        %{code: "invalid", message: "facts-read scope must be a non-empty string"}

      true ->
        fact = ConditionFacts.latest(db, p.kind, p[:scope])
        %{exists: not is_nil(fact), fact: fact}
    end
  end

  defp sentinel_post_details(event, values) when is_list(values) do
    declared = MapSet.new(Enum.map(event.details, & &1.name))

    parsed =
      Enum.reduce_while(values, {:ok, %{}}, fn
        value, {:ok, acc} when is_binary(value) ->
          case String.split(value, "=", parts: 2) do
            [name, detail_value] ->
              cond do
                not MapSet.member?(declared, name) ->
                  {:halt,
                   {:error,
                    %{code: "invalid", message: "event #{event.qualified} has no detail #{name}"}}}

                Map.has_key?(acc, name) ->
                  {:halt,
                   {:error,
                    %{
                      code: "invalid",
                      message: "event detail #{name} was supplied more than once"
                    }}}

                true ->
                  {:cont, {:ok, Map.put(acc, name, detail_value)}}
              end

            _ ->
              {:halt,
               {:error, %{code: "invalid", message: "event detail must use name=value syntax"}}}
          end

        _, _ ->
          {:halt,
           {:error, %{code: "invalid", message: "event detail must use name=value syntax"}}}
      end)

    with {:ok, details} <- parsed do
      missing =
        MapSet.difference(declared, MapSet.new(Map.keys(details)))
        |> MapSet.to_list()
        |> Enum.sort()

      if missing == [],
        do: {:ok, details},
        else:
          {:error,
           %{
             code: "invalid",
             message: "event #{event.qualified} is missing details: #{Enum.join(missing, ", ")}"
           }}
    end
  end

  defp sentinel_post_details(event, _values),
    do: {:error, %{code: "invalid", message: "event #{event.qualified} requires --detail values"}}

  # Whether the gateway proved the post came from a child it launched. A replay
  # reports the binding its original filing received.
  defp sentinel_post_origin(db, %{fact_id: fact_id}) when is_integer(fact_id) do
    case Tightbeam.SentinelLaunches.origin(db, fact_id) do
      :name_only -> %{kind: "name-only"}
      launch -> %{kind: "launch", launch_id: launch.launch_id}
    end
  end

  defp sentinel_post_origin(_db, _fact), do: %{kind: "name-only"}

  defp sentinel_post_key(key) when is_binary(key) and key != "", do: :ok

  defp sentinel_post_key(_key),
    do: {:error, %{code: "invalid", message: "sentinel post requires a non-empty event key"}}

  defp sentinel_post_caller({:process, _id}), do: :ok

  defp sentinel_post_caller(_principal),
    do: {:error, %{code: "not_authorized", message: "sentinel post requires a process caller"}}

  defp sentinel_filter_pairs(values) when is_list(values) do
    Enum.reduce_while(values, {:ok, []}, fn
      value, {:ok, pairs} when is_binary(value) ->
        case String.split(value, "=", parts: 2) do
          [name, detail_value] ->
            {:cont, {:ok, [{name, detail_value} | pairs]}}

          _ ->
            {:halt, {:error, %{code: "invalid", message: "--where must use detail=value syntax"}}}
        end

      _, _ ->
        {:halt, {:error, %{code: "invalid", message: "--where must use detail=value syntax"}}}
    end)
    |> case do
      {:ok, pairs} -> {:ok, Enum.reverse(pairs)}
      {:error, _} = error -> error
    end
  end

  defp sentinel_filter_pairs(nil), do: {:ok, []}

  defp sentinel_filter_pairs(_values),
    do: {:error, %{code: "invalid", message: "--where values must use detail=value syntax"}}

  defp cancel_wake_result(db, call, wake_id) do
    with {:ok, requester} <- cancellation_requester(call[:principal]) do
      command = %{
        wake_id: wake_id,
        expected_origin: call.origin,
        requester: requester,
        reason_kind: "requester_withdrew",
        causal_source: %{
          kind: "verb_call",
          accepted_event: %{
            origin: call.origin,
            session_key: call.session_key,
            principal: call.principal
          }
        },
        outcome: %{kind: "no_replacement"}
      }

      case DB.transaction(db, fn txn ->
             command =
               case Wakes.public_cancellation_outcome_in_txn(txn, command) do
                 {:ok, outcome} -> Map.put(command, :outcome, outcome)
                 :error -> command
               end

             result = Wakes.cancel_in_txn(txn, command)
             # The central cancellation winner owns the state notice.
             Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)
             result
           end) do
        {:ok, {:accepted_in_txn, event_id, %{canceled: true}}}
        when is_integer(event_id) and event_id > 0 ->
          {:accepted_in_txn, event_id, %{canceled: true}}

        {:ok, false} ->
          %{canceled: false}

        {:ok, other} ->
          raise "invalid public wake cancellation result: #{inspect(other)}"

        {:error, error} ->
          raise error
      end
    else
      :error -> %{canceled: false}
    end
  end

  defp cancellation_requester({:user, id}) when is_binary(id) and id != "",
    do: {:ok, %{kind: "user", id: id}}

  defp cancellation_requester({:session, id}) when is_binary(id) and id != "",
    do: {:ok, %{kind: "session", id: id}}

  defp cancellation_requester({:process, id}) when is_binary(id) and id != "",
    do: {:ok, %{kind: "process", id: id}}

  defp cancellation_requester(_principal), do: :error

  defp wake_result(config, db, call) do
    p = call.params

    case call.session_key do
      session_key when is_binary(session_key) ->
        due_at = p[:at] || System.system_time(:millisecond) + (p[:after_ms] || 0)

        result = DB.transaction(db, fn txn -> wake_result_in_txn(config, txn, call) end)

        wake =
          case result do
            {:ok, {:error, error}} -> error
            {:ok, wake} -> wake
            {:error, error} -> raise error
          end

        if is_map(wake) and is_binary(wake[:wake_id]) do
          wake_response(wake)
          |> maybe_add_wait_reason(wake)
          |> maybe_add_replaced_wake_ids(wake)
          |> maybe_add_redirect(wake)
          |> maybe_add_producer_warning(wake)
          |> maybe_add_after_fact_hint(db, p)
        else
          wake
        end

      _ ->
        %{code: "not_found"}
    end
  end

  @doc false
  def wake_in_txn(config, %DB.Txn{} = txn, call),
    do: wake_result_in_txn(config, txn, call)

  defp wake_result_in_txn(_config, txn, call) do
    p = call.params
    session_key = call.session_key
    due_at = p[:at] || System.system_time(:millisecond) + (p[:after_ms] || 0)

    prior =
      if p[:idempotency_key],
        do: Idempotency.get_in_txn(txn, call.origin, "wake", p.idempotency_key)

    if prior do
      wake =
        Wakes.get_in_txn(txn, prior.session_key)
        |> replay_wake_response_in_txn(txn, call.origin, p.idempotency_key)

      if is_map(wake),
        do: Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)

      wake
    else
      {call, wake} = schedule_or_redirect_wake_in_txn(txn, call, session_key, due_at)

      {assignment_item, wake} =
        if is_map(wake), do: Map.pop(wake, :firehose_assignment_item), else: {nil, wake}

      if p[:idempotency_key] && is_map(wake) && is_binary(wake[:wake_id]) do
        Idempotency.put_in_txn(txn, %{
          owner_user_id: call.origin,
          operation: "wake",
          idempotency_key: p.idempotency_key,
          session_key: wake.wake_id
        })

        replayed = replayed_wake_fields(wake)

        if replayed != %{} do
          DB.Txn.q(
            txn,
            "UPDATE wire_idempotency SET responseJson=?3 WHERE ownerUserId=?1 AND operation='wake' AND idempotencyKey=?2",
            [
              call.origin,
              p.idempotency_key,
              JSON.encode!(replayed)
            ]
          )
        end
      end

      if is_map(wake) and is_binary(wake[:wake_id]) do
        publisher_call = Map.put(call, :firehose_assignment_item, assignment_item)
        Tightbeam.Firehose.Publisher.maybe_accepted_in_txn(txn, publisher_call, wake)
      end

      warn_unserved_condition_in_txn(txn, wake, p[:condition_kind])
      |> warn_missing_wait_reason(call, due_at)
    end
  end

  # A plain wake to a session that has already retired goes where retirement
  # sends the wakes still pending then, and tells the reader who it was for.
  defp schedule_or_redirect_wake_in_txn(txn, call, session_key, due_at) do
    case if(plain_wake?(call), do: Org.retired_successor_in_txn(txn, session_key)) do
      nil ->
        {call, schedule_wake_in_txn(txn, call, session_key, due_at)}

      {_retired, nil} ->
        {call,
         %{
           code: "session_retired",
           message:
             "session #{session_key} has retired and has no live successor; nothing was sent"
         }}

      {retired, successor} ->
        prompt =
          "[This message was first meant for \"#{retired.display_name}\" (#{session_key}), " <>
            "which has retired.]\n\n" <> call.params.prompt

        call =
          %{call | session_key: successor, params: %{call.params | prompt: prompt}}
          |> Map.put(:prod_recipient_session_key, session_key)

        wake = schedule_wake_in_txn(txn, call, successor, due_at)

        if is_map(wake) and is_binary(wake[:wake_id]),
          do: {call, Map.merge(wake, %{redirected_from: session_key, redirected_to: successor})},
          else: {call, wake}
    end
  end

  # Rule remedies and lineage wakes choose their own recipients.
  defp plain_wake?(%{principal: {:remedy, _}}), do: false

  defp plain_wake?(%{params: p} = call) do
    is_nil(Map.get(call, :target_role)) and is_nil(p[:cron]) and is_nil(p[:condition_kind]) and
      is_nil(p[:predicate]) and p[:after_turn] != true and p[:replace_queued] != true and
      is_nil(p[:assignment_id]) and is_nil(p[:reresolve])
  end

  defp warn_missing_wait_reason(%{wake_id: _} = wake, %{principal: {:session, _}} = call, due_at) do
    p = call.params

    waiting? =
      is_binary(p[:cron]) or is_binary(p[:condition_kind]) or is_map(p[:predicate]) or
        p[:after_turn] == true or due_at > System.system_time(:millisecond)

    if waiting? and is_nil(wake[:wait_reason]) do
      warning = %{
        code: "missing_wait_reason",
        message: "Wait scheduled without a reason. Add --wait-reason with a short explanation."
      }

      Map.update(wake, :warnings, [warning], &(&1 ++ [warning]))
    else
      wake
    end
  end

  defp warn_missing_wait_reason(wake, _call, _due_at), do: wake

  # What a repeated key must return that the wake row does not hold.
  @replayed_wake_fields %{
    replaced_wake_ids: "replacedWakeIds",
    redirected_from: "redirectedFrom",
    redirected_to: "redirectedTo"
  }

  defp replayed_wake_fields(wake) do
    for {field, name} <- @replayed_wake_fields, Map.has_key?(wake, field), into: %{} do
      {name, Map.fetch!(wake, field)}
    end
  end

  defp replay_wake_response_in_txn(wake, txn, owner, key) when is_map(wake) do
    case DB.Txn.q(
           txn,
           "SELECT responseJson FROM wire_idempotency WHERE ownerUserId=?1 AND operation='wake' AND idempotencyKey=?2",
           [owner, key]
         ) do
      [[response]] when is_binary(response) ->
        stored = JSON.decode!(response)

        for {field, name} <- @replayed_wake_fields, Map.has_key?(stored, name), into: wake do
          {field, Map.fetch!(stored, name)}
        end

      [[nil]] ->
        wake
    end
  end

  defp replay_wake_response_in_txn(wake, _txn, _owner, _key), do: wake

  defp maybe_add_redirect(response, %{redirected_from: from, redirected_to: to}),
    do: Map.merge(response, %{redirected_from: from, redirected_to: to})

  defp maybe_add_redirect(response, _wake), do: response

  defp maybe_add_replaced_wake_ids(response, %{replaced_wake_ids: ids}),
    do: Map.put(response, :replaced_wake_ids, ids)

  defp maybe_add_replaced_wake_ids(response, _wake), do: response

  @doc false
  def warn_unserved_condition_in_txn(txn, %{wake_id: _} = wake, kind) when is_binary(kind) do
    if ConditionFacts.substrate_defined_kind?(kind) or FactProducers.served_in_txn?(txn, kind) do
      wake
    else
      message =
        "warning: no running producer has claimed fact kind '#{kind}'. Your wait is scheduled. " <>
          "It wakes you if something files '#{kind}' for this scope; otherwise it wakes you at its fallback."

      Map.put(wake, :warnings, [%{code: "no-live-producer", kind: kind, message: message}])
    end
  end

  def warn_unserved_condition_in_txn(_txn, wake, _kind), do: wake

  defp maybe_add_producer_warning(response, %{warnings: warnings}),
    do: Map.put(response, :warnings, warnings)

  defp maybe_add_producer_warning(response, _wake), do: response

  defp schedule_wake_in_txn(txn, call, session_key, due_at) do
    case validate_immediate_assignment_reference_in_txn(txn, call) do
      :ok ->
        case replacement_assignment_id_in_txn(txn, call, session_key) do
          {:ok, replacement_assignment_id} ->
            schedule_wake_in_txn(txn, call, session_key, due_at, replacement_assignment_id)

          {:error, error} ->
            error
        end

      {:error, error} ->
        error
    end
  end

  defp validate_immediate_assignment_reference_in_txn(txn, %{params: params} = call) do
    if immediate_assignment_pointer_request?(params) and not is_nil(params[:assignment_id]) do
      case params[:assignment_id] do
        assignment_id when is_binary(assignment_id) and assignment_id != "" ->
          if visible_wake_assignment_in_txn(txn, assignment_id, call) do
            :ok
          else
            {:error,
             %{
               code: "unknown_assignment",
               message: "unknown assignment: #{assignment_id}"
             }}
          end

        _ ->
          {:error, %{code: "invalid", message: "assignmentId must be a non-empty string"}}
      end
    else
      :ok
    end
  end

  defp immediate_assignment_pointer_request?(params) do
    is_nil(params[:after_ms]) and is_nil(params[:at]) and is_nil(params[:condition_kind]) and
      is_nil(params[:predicate]) and params[:after_turn] != true and
      params[:replace_queued] != true and is_nil(params[:cron])
  end

  defp visible_wake_assignment_in_txn(txn, assignment_id, %{principal: nil} = call) do
    case principal_caller(txn, call) do
      %{caller_session: %{session_key: session_key}} ->
        StateResources.query_assignment(txn, assignment_id, %{principal: {:session, session_key}})

      %{owner_user_id: user_id} when is_binary(user_id) ->
        StateResources.query_assignment(txn, assignment_id, %{principal: {:user, user_id}})

      _ ->
        nil
    end
  end

  defp visible_wake_assignment_in_txn(txn, assignment_id, call),
    do: StateResources.query_assignment(txn, assignment_id, call)

  defp schedule_wake_in_txn(txn, call, session_key, due_at, replacement_assignment_id) do
    p = call.params

    cond do
      is_map(p[:predicate]) or p[:after_turn] == true ->
        Wakes.register_wait_in_txn(txn, %{
          session_key: session_key,
          target_role: Map.get(call, :target_role),
          origin: call.origin,
          prompt: p.prompt,
          due_at: due_at,
          assignment_id: p[:assignment_id],
          replacement_assignment_id: replacement_assignment_id,
          predicate: p[:predicate],
          after_turn: p[:after_turn] == true,
          firehose_capture_item: call[:firehose_in_txn] == true,
          wait_reason: p[:wait_reason],
          registrant_session_key: creator_session_key(call[:principal]),
          owner_user_id: wait_owner_user_id_in_txn(txn, call[:principal])
        })

      p[:condition_kind] == "subagent_stop" ->
        caller_session = creator_session_key(call[:principal])

        case SubagentMarkers.resolve_subagent_in_txn(txn, caller_session, p[:condition_scope]) do
          nil ->
            %{
              code: "subagent_not_found",
              message: "no subagent for this session and adapter handle"
            }

          subagent_ref ->
            if SubagentMarkers.stopped_in_txn?(txn, subagent_ref) do
              %{
                code: "subagent_already_stopped",
                subagent_ref: subagent_ref
              }
            else
              schedule_wake_row_in_txn(
                txn,
                call,
                session_key,
                due_at,
                "subagent_stop",
                subagent_ref,
                replacement_assignment_id
              )
            end
        end

      true ->
        schedule_wake_row_in_txn(
          txn,
          call,
          session_key,
          due_at,
          p[:condition_kind],
          p[:condition_scope],
          replacement_assignment_id
        )
    end
  end

  defp valid_cron_request?(p) do
    not Map.has_key?(p, :cron) or
      (Tightbeam.CronWake.valid?(p.cron) and
         Enum.all?(
           [
             :at,
             :after_ms,
             :condition_kind,
             :predicate,
             :after_turn,
             :replace_queued,
             :prod_id
           ],
           &is_nil(p[&1])
         ))
  end

  defp valid_wait_request_shape?(p) do
    predicate_present? = Map.has_key?(p, :predicate)
    predicate? = is_map(p[:predicate])
    after_turn_present? = Map.has_key?(p, :after_turn)
    after_turn? = p[:after_turn] == true
    replace_present? = Map.has_key?(p, :replace_queued)
    replace_queued? = p[:replace_queued] == true
    prod_id = p[:prod_id]
    wait? = predicate? or after_turn?

    cond do
      predicate_present? and not predicate? ->
        false

      after_turn_present? and not after_turn? ->
        false

      replace_present? and p[:replace_queued] not in [true, false] ->
        false

      Map.has_key?(p, :prod_id) and
          (not is_binary(prod_id) or String.trim(prod_id) == "") ->
        false

      is_binary(prod_id) and
          (wait? or is_binary(p[:condition_kind]) or is_binary(p[:cron]) or replace_queued?) ->
        false

      predicate? and after_turn? ->
        false

      wait? and not (is_binary(p[:assignment_id]) and p.assignment_id != "") ->
        false

      replace_queued? and
          not (is_binary(p[:replacement_assignment_id]) and p.replacement_assignment_id != "") ->
        false

      replace_queued? and wait? ->
        false

      wait? and is_binary(p[:condition_kind]) ->
        false

      predicate? and is_nil(p[:after_ms]) and is_nil(p[:at]) ->
        false

      after_turn? and (not is_nil(p[:after_ms]) or not is_nil(p[:at])) ->
        false

      true ->
        true
    end
  end

  defp wait_owner_user_id_in_txn(txn, {:session, session_key}) do
    case DB.Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [session_key]) do
      [[owner_user_id]] -> owner_user_id
      [] -> nil
    end
  end

  defp wait_owner_user_id_in_txn(_txn, {:user, owner_user_id}), do: owner_user_id
  defp wait_owner_user_id_in_txn(_txn, _principal), do: nil

  defp wait_owner_user_id_in_txn_for_db(db, principal) do
    case DB.transaction(db, &wait_owner_user_id_in_txn(&1, principal)) do
      {:ok, owner_user_id} -> owner_user_id
      {:error, error} -> raise error
    end
  end

  defp schedule_wake_row_in_txn(
         txn,
         call,
         session_key,
         due_at,
         condition_kind,
         condition_scope,
         replacement_assignment_id
       ) do
    case revalidate_remedy_assignment_in_txn(txn, call) do
      :ready ->
        schedule_validated_wake_row_in_txn(
          txn,
          call,
          session_key,
          due_at,
          condition_kind,
          condition_scope,
          replacement_assignment_id
        )

      :assignment_not_open ->
        %{
          suppressed: true,
          reason: :assignment_not_open,
          assignment_id: wake_assignment_id_in_txn(txn, call)
        }
    end
  end

  defp revalidate_remedy_assignment_in_txn(
         txn,
         %{
           principal: {:remedy, %{action: "wake"}},
           bound_assignment_id: assignment_id
         }
       )
       when is_binary(assignment_id) do
    case DB.Txn.q(txn, "SELECT state FROM assignments WHERE id = ?1", [assignment_id]) do
      [["open"]] -> :ready
      _ -> :assignment_not_open
    end
  end

  defp revalidate_remedy_assignment_in_txn(_txn, _call), do: :ready

  defp schedule_validated_wake_row_in_txn(
         txn,
         call,
         session_key,
         due_at,
         condition_kind,
         condition_scope,
         replacement_assignment_id
       ) do
    p = call.params
    assignment_id = wake_assignment_id_in_txn(txn, call)
    continuation = dated_continuation_assignment_id_in_txn(txn, call, session_key)
    future? = due_at > System.system_time(:millisecond)

    explicit_timed_wait? =
      Map.has_key?(p, :wait_reason) and future? and call.principal == {:session, session_key} and
        is_nil(p[:cron]) and p[:replace_queued] != true

    wait? =
      is_binary(condition_kind) or (future? and is_binary(continuation)) or explicit_timed_wait?

    # Optional paths historically accept null/blank as omitted. Existing explicit
    # holder waits still require their reason; malformed nonblank values are refused.
    reason = p[:wait_reason]

    omitted? = is_nil(reason) or (is_binary(reason) and String.trim(reason) == "")

    with :ok <-
           if(wait? or not omitted?,
             do: Tightbeam.WaitReason.validate(reason, "--wait-reason"),
             else: :ok
           ) do
      # Immediate assignment pointers and recurring crons are references, not holder work.
      # Keep the assignment on each wake without counting its creation as activity.
      activity_assignment_id =
        if immediate_assignment_pointer_request?(p) or is_binary(p[:cron]),
          do: nil,
          else: assignment_id

      Wakes.schedule_in_txn(txn, %{
        session_key: session_key,
        target_role: Map.get(call, :target_role),
        target_user_id: Map.get(call, :target_user_id),
        origin: call.origin,
        prompt: p.prompt,
        cron: p[:cron],
        due_at: due_at,
        condition_kind: condition_kind,
        condition_scope: condition_scope,
        wait_reason: if(not omitted?, do: reason, else: nil),
        creator_session_key: creator_session_key(call[:principal]),
        # A class is the sender's election. An explicit time is also the
        # sender's election and inhibits batching without discarding the class.
        class: p[:class],
        replacement_assignment_id: replacement_assignment_id,
        compact_trigger:
          match?({kind, _} when kind in [:session, :user], call.principal) and
            (is_integer(p[:at]) or is_integer(p[:after_ms]) or is_binary(condition_kind)),
        sender_scheduled:
          not is_nil(p[:at]) or not is_nil(p[:after_ms]) or
            not is_nil(replacement_assignment_id),
        reresolve: p[:reresolve],
        reresolve_seed: p[:reresolve_seed],
        reresolve_rung: p[:reresolve_rung],
        dated_continuation_assignment_id: continuation,
        # Typed waits validate the assignment through register_wait_in_txn/2.
        # Internal process and bound remedy wakes continue to use their carriers.
        assignment_id: assignment_id,
        prod_id: p[:prod_id],
        prod_sender: prod_sender(call[:principal]),
        prod_recipient_session_key: call[:prod_recipient_session_key],
        activity_assignment_id: activity_assignment_id,
        firehose_capture_item: call[:firehose_in_txn] == true
      })
    end
  end

  defp replacement_assignment_id_in_txn(txn, call, session_key) do
    if call.params[:replace_queued] == true do
      assignment_id = call.params[:replacement_assignment_id]

      with {:session, sender_session} <- call.principal,
           true <- replacement_origin_matches_sender?(txn, call.origin, sender_session),
           true <- is_binary(assignment_id) and assignment_id != "",
           [[1]] <-
             DB.Txn.q(
               txn,
               "SELECT 1 FROM assignments WHERE id=?1 AND holderKey=?2 AND state='open'",
               [assignment_id, session_key]
             ),
           true <- not (is_map(call.params[:predicate]) or call.params[:after_turn] == true) do
        {:ok, assignment_id}
      else
        _ ->
          {:error,
           %{
             code: "replace_queued_refused",
             message:
               "--replace-queued requires a session sender and its open assignment's holder"
           }}
      end
    else
      {:ok, nil}
    end
  end

  defp replacement_origin_matches_sender?(_txn, "session:" <> origin_session, sender),
    do: origin_session == sender

  defp replacement_origin_matches_sender?(txn, "agent:" <> role, sender) do
    Tightbeam.Origin.resolve_agent(txn, role) == {:ok, sender, false}
  end

  defp replacement_origin_matches_sender?(_txn, _origin, _sender), do: false

  defp wake_assignment_id_in_txn(_txn, %{principal: {:process, "tightbeam"}} = call),
    do: call.params[:assignment_id]

  defp wake_assignment_id_in_txn(
         _txn,
         %{
           principal: {:remedy, %{action: "wake"}},
           bound_assignment_id: assignment_id
         }
       )
       when is_binary(assignment_id),
       do: assignment_id

  defp wake_assignment_id_in_txn(_txn, %{principal: {:session, _}, params: params}),
    do: scheduled_wake_assignment_id(params) || immediate_wake_assignment_id(params)

  defp wake_assignment_id_in_txn(_txn, %{principal: {kind, _}, params: params})
       when kind in [:user, :process],
       do: scheduled_wake_assignment_id(params) || immediate_wake_assignment_id(params)

  defp wake_assignment_id_in_txn(_txn, _call), do: nil

  defp prod_sender({kind, id}) when kind in [:session, :user, :process] and is_binary(id),
    do: %{kind: Atom.to_string(kind), id: id}

  defp prod_sender(_), do: nil

  defp scheduled_wake_assignment_id(params) do
    if is_number(params[:after_ms]) or is_number(params[:at]) or
         is_binary(params[:condition_kind]) or is_binary(params[:cron]),
       do: params[:assignment_id],
       else: nil
  end

  defp immediate_wake_assignment_id(params) do
    if immediate_assignment_pointer_request?(params), do: params[:assignment_id], else: nil
  end

  defp dated_continuation_assignment_id_in_txn(txn, call, session_key) do
    p = call.params

    with {:session, ^session_key} <- call.principal,
         true <- is_nil(Map.get(call, :target_role)),
         assignment_id when is_binary(assignment_id) and assignment_id != "" <- p[:assignment_id],
         true <- is_integer(p[:at]) or is_integer(p[:after_ms]),
         true <-
           is_nil(p[:condition_kind]) and is_nil(p[:predicate]) and
             p[:after_turn] != true and is_nil(p[:cron]) and
             p[:replace_queued] != true,
         [[1]] <-
           DB.Txn.q(
             txn,
             "SELECT 1 FROM assignments WHERE id=?1 AND holderKey=?2 AND state='open'",
             [assignment_id, session_key]
           ) do
      assignment_id
    else
      _ -> nil
    end
  end

  defp creator_session_key({:session, key}), do: key
  defp creator_session_key(_principal), do: nil

  defp wake_response(%{wait_mode: mode} = wake) when is_binary(mode) do
    %{
      wake_id: wake.wake_id,
      due_at: wake.due_at,
      state: wake.state,
      recognition_path: wake.recognition_path,
      eligible: wait_response_eligible?(wake)
    }
  end

  defp wake_response(%{class: class} = wake) when is_binary(class) do
    %{
      wake_id: wake.wake_id,
      due_at: wake.due_at,
      state: wake.state,
      class: class,
      delivery_rule: wake[:delivery_rule]
    }
  end

  defp wake_response(wake) do
    %{wake_id: wake.wake_id, due_at: wake.due_at, state: wake.state}
  end

  defp maybe_add_wait_reason(response, %{wait_reason: reason}) when is_binary(reason),
    do: Map.put(response, :wait_reason, reason)

  defp maybe_add_wait_reason(response, _wake), do: response

  defp maybe_add_after_fact_hint(response, db, params) do
    if is_integer(params[:after_ms]) and params.after_ms > 0 and is_nil(params[:at]) and
         is_nil(params[:condition_kind]) and is_nil(params[:predicate]) and
         params[:after_turn] != true and is_binary(params[:assignment_id]) do
      case Assignments.condition_wait_hint(db, params.assignment_id) do
        %{kind: kind, scope: scope} = hint ->
          record_message =
            case Map.get(hint, :record_dependency) do
              %{message: message} when is_binary(message) -> message
              _ -> "This recheck can wait on #{kind} at scope #{scope}."
            end

          Map.put(
            response,
            :fact_hint,
            Map.merge(hint, %{
              advisory: true,
              message:
                "Advisory: #{record_message} The legacy --when-fact #{kind} at scope " <>
                  "#{scope} resolves only on its completion-attestation producer."
            })
          )

        _ ->
          response
      end
    else
      response
    end
  end

  defp wait_response_eligible?(%{originating_turn_seq: nil}), do: true
  defp wait_response_eligible?(_wake), do: false

  defp valid_reresolve?(p) do
    case {p[:reresolve], p[:reresolve_seed], p[:reresolve_rung]} do
      {nil, nil, nil} -> true
      {"lineage", seed, rung} -> not is_nil(seed) and not is_nil(rung)
      _ -> false
    end
  end

  defp spawn_result(config, db, call) do
    p = call.params
    max_live_sessions = Map.get(config, :max_live_sessions_per_user)

    case spawn_caller(db, call) do
      nil ->
        %{code: "unknown_caller"}

      %{code: _} = error ->
        error

      caller ->
        prior = Idempotency.get(db, caller.owner_user_id, "spawn", p.idempotency_key)

        case prior do
          %{session_key: session_key} ->
            spawn_replay(db, session_key)

          nil ->
            case held_spawn_name_refusal(db, p[:handle]) do
              nil ->
                if is_integer(max_live_sessions) and max_live_sessions > 0 and
                     length(Org.list_for_user(db, caller.owner_user_id, false)) >=
                       max_live_sessions do
                  spawn_cap_exceeded(max_live_sessions, caller.owner_user_id)
                else
                  case spawn_account_call(config, db, call) do
                    {:ok, call} -> create_spawn(config, db, call, caller)
                    {:error, denial} -> denial
                  end
                end

              refusal ->
                refusal
            end
        end
    end
  end

  # `spawn --account` places the session on the account's harness and host.
  defp spawn_account_call(config, db, %{params: %{account: account} = p} = call)
       when is_binary(account) do
    with true <- Map.get(config, :provider_accounts_enabled, false),
         {:ok, [[harness, host]]} <-
           DB.query(
             db,
             "SELECT harness, host FROM provider_accounts WHERE id=?1 AND loginState!='removed'",
             [account]
           ) do
      if (is_nil(p[:harness]) or p.harness == harness) and (is_nil(p[:host]) or p.host == host) do
        {:ok, %{call | params: Map.merge(p, %{harness: harness, host: host})}}
      else
        {:error,
         account_pin_error(
           {:account_route_mismatch, %{harness: p[:harness] || harness, host: p[:host] || host},
            %{harness: harness, host: host}},
           account
         )}
      end
    else
      false -> {:error, provider_accounts_disabled_error()}
      {:ok, []} -> {:error, account_pin_error(:unknown_account, account)}
    end
  end

  defp spawn_account_call(_config, _db, call), do: {:ok, call}

  defp spawn_caller(_db, %{principal: {:remedy, %{action: "spawn", owner: owner}}})
       when is_binary(owner),
       do: %{owner_user_id: owner, caller_session: nil}

  defp spawn_caller(db, call), do: creation_caller(db, call)

  defp wake_principal_allowed?(_db, %{principal: {:remedy, %{action: "wake"}}}), do: true
  defp wake_principal_allowed?(db, call), do: not is_nil(principal_caller(db, call))

  defp create_spawn(config, db, call, caller) do
    p = call.params
    defaults = defaults(config, db)
    archetype_name = p[:archetype] || defaults.archetype

    # Identity must exist; placement is constitutional set membership
    # (spec §Placement) — Placement denies, we relay, nobody judges.
    case Archetypes.resolve(archetype_name) do
      {:ok, archetype} ->
        case archetype do
          %{ephemeral: true} when is_nil(caller.caller_session) ->
            %{
              code: "ephemeral_requires_caller",
              message: "ephemeral spawns require a calling agent"
            }

          %{ephemeral: true} when is_map_key(p, :work_item_id) ->
            %{
              code: "ephemeral_obligation",
              message: "ephemeral spawns cannot bind work items"
            }

          %{ephemeral: true} ->
            if Tightbeam.Ephemeral.available?(db) do
              create_available_spawn(config, db, call, caller, archetype)
            else
              %{code: "ephemeral_unavailable", message: "ephemeral migration failed"}
            end

          _ ->
            create_available_spawn(config, db, call, caller, archetype)
        end

      {:error, error} ->
        error
    end
  end

  defp create_available_spawn(config, db, call, caller, archetype) do
    p = call.params

    override_result =
      if Map.has_key?(p, :overrides) do
        Archetypes.normalize_overrides(config.base_dir, archetype, p.overrides)
      else
        {:ok, nil}
      end

    case override_result do
      {:ok, overrides} ->
        create_routed_spawn(config, db, call, caller, archetype, overrides)

      {:error, denial} ->
        classified_spawn_denial(denial, "config_denied", "placement_denied")
    end
  end

  # Registry routes: an explicit `--harness` wins over the archetype's first
  # model preference, and the one selected module is used throughout.
  defp create_routed_spawn(config, db, call, caller, archetype, overrides) do
    p = call.params

    first_entry =
      if spawn_preference_ring?(archetype, p) do
        archetype |> Map.get(:model_preference_entries, []) |> List.first()
      end

    preferred_harness = first_entry && first_entry.harness

    harness =
      p[:harness] || preferred_harness || archetype.defaults[:harness] ||
        config.default_harness

    case enabled_spawn_harness(harness) do
      {:error, denial} when not is_nil(preferred_harness) ->
        classified_spawn_denial(denial, "config_denied", "placement_denied")

      {:error, denial} ->
        denial

      {:ok, module} ->
        default_model = archetype.defaults[:model] || config.default_model

        with {:ok, placement} <-
               resolve_spawn_host(config, db, archetype, p, module, default_model) do
          create_spawn(
            config,
            db,
            call,
            caller,
            archetype,
            Map.put(placement, :module, module),
            overrides
          )
        else
          {:error, denial} ->
            classified_spawn_denial(denial, "config_denied", "placement_denied")
        end
    end
  end

  defp enabled_spawn_harness(harness) do
    case Harness.enabled_module(harness) do
      nil when is_binary(harness) or is_atom(harness) ->
        {:error, %{code: "unknown_harness", message: "unknown harness: #{harness}"}}

      nil ->
        {:error, %{code: "unknown_harness", message: "expected a registered harness name"}}

      module ->
        {:ok, module}
    end
  end

  defp resolve_spawn_host(config, db, archetype, %{host: host} = p, module, default_model)
       when is_binary(host) do
    with {:ok, resolved} <-
           Placement.resolve(archetype, host, Placement.hosts(config.base_dir, db)) do
      if spawn_preference_ring?(archetype, p) do
        resolve_spawn_preference_for_host(config, db, archetype, resolved, module)
      else
        {:ok, %{host: resolved}}
      end
    end
  end

  defp resolve_spawn_host(
         config,
         db,
         %{where: ["*"]} = archetype,
         p,
         module,
         default_model
       ) do
    with {:ok, resolved} <-
           Placement.resolve(archetype, nil, Placement.hosts(config.base_dir, db)) do
      if spawn_preference_ring?(archetype, p) do
        resolve_spawn_preference_for_host(config, db, archetype, resolved, module)
      else
        {:ok, %{host: resolved}}
      end
    end
  end

  defp resolve_spawn_host(config, db, archetype, p, module, default_model) do
    hosts = Placement.hosts(config.base_dir, db)
    harness = module.wire_name()

    case archetype.where do
      [host] when is_map_key(hosts, host) ->
        if spawn_preference_ring?(archetype, p) do
          resolve_spawn_preference_for_host(config, db, archetype, host, module)
        else
          {:ok, %{host: host}}
        end

      _multiple_or_missing ->
        resolve_spawn_host_candidates(
          config,
          db,
          archetype,
          p,
          module,
          default_model,
          hosts,
          harness
        )
    end
  end

  defp resolve_spawn_host_candidates(
         config,
         db,
         archetype,
         p,
         module,
         default_model,
         hosts,
         harness
       ) do
    result =
      Enum.reduce_while(archetype.where, %{failures: [], incidents: []}, fn host, acc ->
        candidate =
          if spawn_preference_ring?(archetype, p) do
            resolve_spawn_preference_for_host(config, db, archetype, host, module)
          else
            with {:ok, ^host} <- Placement.resolve(archetype, host, hosts),
                 nil <- spawn_credential_incident(config, db, host, harness, account: p[:account]),
                 model = spawn_model_selection(host, harness, p, default_model),
                 {:ok, routed} <-
                   spawn_candidate_route(config, db, host, harness, module, model, p) do
              {:ok, %{host: host, model: model, routed: routed}}
            else
              %{} = open_incident ->
                {:error,
                 %{
                   code: "terminal_credential_failure",
                   message: "catalog suppressed by incident #{open_incident.id}",
                   incident: open_incident
                 }}

              other ->
                other
            end
          end

        case candidate do
          {:ok, placement} ->
            {:halt,
             {:ok, Map.put(placement, :terminal_redirect_incidents, Enum.reverse(acc.incidents))}}

          {:error, %Unroutable{} = unroutable} ->
            {:cont,
             %{acc | failures: [{host, {:error, routing_error(unroutable)}} | acc.failures]}}

          {:error, %{incident: open_incident} = denial} ->
            {:cont,
             %{
               failures: [{host, {:error, Map.delete(denial, :incident)}} | acc.failures],
               incidents: [open_incident.id | acc.incidents]
             }}

          {:error, denial} ->
            {:cont, %{acc | failures: [{host, {:error, denial}} | acc.failures]}}
        end
      end)

    case result do
      {:ok, placement} ->
        {:ok, placement}

      %{failures: failures} ->
        causes =
          failures
          |> Enum.reverse()
          |> Enum.map_join("\n", fn {host, {:error, denial}} ->
            "  #{host}: #{denial.message}"
          end)

        {:error,
         %{
           code: "host_unready",
           message:
             "no host in archetype #{archetype.name}'s where can run #{harness}:\n#{causes}"
         }}
    end
  end

  # A spawn with no explicit harness/model starts with the archetype's first
  # preference. No harness call occurs until its first turn.
  defp spawn_preference_ring?(archetype, params) do
    is_nil(params[:harness]) and
      Model.named_fields(params) == %{} and
      archetype.model_preferences != []
  end

  defp spawn_candidate_route(config, db, host, harness, module, model, p) do
    with {:ok, routed} <-
           validate_catalog_model(config, host, harness, model, from_default?(p)),
         routed = route_on_account(config, db, routed, host, account: p[:account]),
         :ok <- validate_credential(config, routed, host),
         :ok <-
           Spinup.ensure_ready(config, module.id(), host, spinup_opts(config, db, routed)),
         do: {:ok, routed}
  end

  defp resolve_spawn_preference_for_host(config, db, archetype, host, module) do
    resolve_routed_spawn_preference(config, db, archetype, host, module)
  end

  defp resolve_routed_spawn_preference(config, db, archetype, host, module) do
    [%Model{} = model | _] = archetype.model_preferences
    harness = module.wire_name()

    with nil <- spawn_credential_incident(config, db, host, harness, []),
         {:ok, routed} <- Route.resolve(module, host, model, route_target(config, host)),
         routed = route_on_account(config, db, routed, host, []),
         :ok <- validate_credential(config, routed, host),
         :ok <-
           Spinup.ensure_ready(
             config,
             module.id(),
             host,
             spinup_opts(config, db, routed)
           ) do
      {:ok, %{host: host, model: model, routed: routed}}
    else
      %{} = open_incident ->
        {:error,
         %{
           code: "terminal_credential_failure",
           message: "catalog suppressed by incident #{open_incident.id}",
           incident: open_incident
         }}

      {:error, denial} ->
        {:error, denial}
    end
  end

  defp create_spawn(config, db, call, caller, archetype, placement, overrides) do
    p = call.params
    max_live_sessions = Map.get(config, :max_live_sessions_per_user)
    host = placement.host
    defaults = defaults(config, db)

    module = placement.module

    harness_string = module.wire_name()
    harness_atom = module.id()
    sessions = Org.list_for_user(db, caller.owner_user_id, false)

    # A named model carries only the effort the caller explicitly supplied.
    default_model = archetype.defaults[:model] || defaults.model

    identity_name = Placement.identity_name(config, archetype, overrides, harness_atom)

    prepared =
      case placement do
        %{model: %Model{} = model, routed: routed} ->
          {:ok, {model, routed}}

        %{host: ^host} ->
          model = spawn_model_selection(host, harness_string, p, default_model)

          with nil <-
                 spawn_credential_incident(config, db, host, harness_string, account: p[:account]),
               {:ok, routed} <-
                 ready_route(
                   config,
                   db,
                   host,
                   harness_string,
                   harness_atom,
                   model,
                   from_default?(p),
                   account: p[:account]
                 ) do
            {:ok, {model, routed}}
          else
            %{id: incident_id} ->
              {:error,
               %{
                 code: "terminal_credential_failure",
                 message: "catalog suppressed by incident #{incident_id}"
               }}

            other ->
              other
          end
      end

    # Placement resolves the host before checking credentials and runtime
    # readiness for the session's selected harness.
    with {:ok, {model, routed}} <- prepared do
      input = %{
        display_name: p.display_name,
        kind: "custom",
        owner_user_id: caller.owner_user_id,
        origin: call.origin,
        spawned_by: caller.caller_session && caller.caller_session.session_key,
        handle: p[:handle],
        order_index: length(sessions),
        archetype: archetype.name,
        overrides: overrides,
        identity_name: identity_name,
        host: host,
        harness: harness_string,
        provider: routed.provider,
        model: model
      }

      session_result =
        DB.transaction(db, fn txn ->
          case Idempotency.get_in_txn(
                 txn,
                 caller.owner_user_id,
                 "spawn",
                 p.idempotency_key
               ) do
            nil ->
              with :ok <- spawn_fence_check_in_txn(txn, routed, host),
                   nil <- held_spawn_name_refusal(txn, p[:handle]),
                   true <- not is_nil(Archetypes.get(archetype.name)) do
                if spawn_cap_reached_in_txn?(
                     txn,
                     caller.owner_user_id,
                     max_live_sessions
                   ) do
                  {:cap_exceeded, max_live_sessions}
                else
                  staffing =
                    DeliveryResponsibilities.check_staffing_owner_in_txn(
                      txn,
                      Map.put(call, :verb, "spawn"),
                      owner_user_id: caller.owner_user_id,
                      target_archetype: archetype.name
                    )

                  case staffing do
                    %{code: _} = denial ->
                      {:delivery_owner_denied, denial}

                    staffing ->
                      session = Org.create_in_txn(txn, input)

                      if is_binary(p[:account]) do
                        {:ok, _} =
                          Tightbeam.SessionAccountPins.pin_in_txn(
                            txn,
                            session.session_key,
                            p.account,
                            call.origin
                          )
                      end

                      # Staffing-owner facts are stated as FYIs on the spawned session.
                      :ok =
                        Tightbeam.RecordFyis.put_in_txn(
                          txn,
                          "session",
                          session.session_key,
                          staffing_fyi(staffing)
                        )

                      if is_nil(caller.caller_session) and
                           String.starts_with?(call.origin, "user:") and
                           spawn_preference_ring?(archetype, p) do
                        EventLog.lifecycle_in_txn(
                          txn,
                          "role_model_choices",
                          session.session_key,
                          JSON.encode!(%{
                            firstModel: published_identity(model),
                            choices:
                              archetype
                              |> Map.get(:model_preference_entries, [])
                              |> Enum.drop(1)
                              |> Enum.map(&role_model_choice_wire/1)
                          })
                        )
                      end

                      if archetype.ephemeral do
                        Tightbeam.Ephemeral.stamp_in_txn(
                          txn,
                          session.session_key,
                          caller.caller_session.session_key
                        )
                      end

                      if p[:handle] do
                        Roles.create_in_txn!(
                          txn,
                          p.handle,
                          caller.owner_user_id,
                          session.session_key
                        )
                      end

                      Idempotency.put_in_txn(txn, %{
                        owner_user_id: caller.owner_user_id,
                        operation: "spawn",
                        idempotency_key: p.idempotency_key,
                        session_key: session.session_key
                      })

                      Enum.each(
                        Map.get(placement, :terminal_redirect_incidents, []),
                        fn incident_id ->
                          TerminalCredentialFailure.record_redirect_in_txn(
                            txn,
                            incident_id,
                            "spawn:" <> caller.owner_user_id <> ":" <> p.idempotency_key,
                            session.host
                          )
                        end
                      )

                      {:created, session}
                  end
                end
              else
                {:error, denial} ->
                  {:spawn_denied, denial}

                false ->
                  {:error, :unknown_archetype}

                refusal ->
                  {:name_taken, refusal}
              end

            prior ->
              {:replayed, prior.session_key}
          end
        end)

      case session_result do
        {:error, %Tightbeam.Org.DisplayNameError{} = error} ->
          %{ok: false, code: error.code, message: error.message}

        {:ok, {:cap_exceeded, cap}} ->
          spawn_cap_exceeded(cap, caller.owner_user_id)

        {:ok, {:spawn_denied, denial}} ->
          denial

        {:ok, {:name_taken, refusal}} ->
          refusal

        {:ok, {:error, :unknown_archetype}} ->
          %{code: "unknown_archetype", message: "no such archetype: #{archetype.name}"}

        {:ok, {:delivery_owner_denied, denial}} ->
          denial

        {:error, %Roles.TransactionError{error: error}} ->
          classified_denial("config_denied", error)

        {:error, %DB.ReferenceFenceError{archetypes: names}} ->
          %{
            code: "archetype_release_in_progress",
            message:
              "cannot spawn #{archetype.name} while it is being released: #{Enum.join(names, ", ")}"
          }

        {:error, error} ->
          raise error

        {:ok, {:created, session}} ->
          finish_spawn(db, call, caller, session)

        {:ok, {:replayed, session_key}} ->
          spawn_replay(db, session_key)
      end
    else
      {:error, denial} ->
        classified_denial("placement_denied", denial)
    end
  end

  defp spawn_fence_check_in_txn(txn, routed, host) do
    harness = routed.harness
    slot = Map.get(routed, :account_slot, "shared")

    if Tightbeam.HarnessRouteCustody.turn_parked_in_txn?(
         txn,
         {Harness.parse!(harness).id(), slot, host}
       ) do
      {:error,
       %{
         code: "harness_fenced",
         message: "cannot spawn: selected harness #{harness} on host #{host} is fenced"
       }}
    else
      :ok
    end
  end

  defp spawn_cap_reached_in_txn?(_txn, _owner_user_id, cap)
       when not is_integer(cap) or cap <= 0,
       do: false

  defp spawn_cap_reached_in_txn?(txn, owner_user_id, cap) do
    [[active]] =
      Txn.q(
        txn,
        "SELECT COUNT(*) FROM sessions WHERE ownerUserId = ?1 AND state = 'active'",
        [owner_user_id]
      )

    active >= cap
  end

  defp spawn_cap_exceeded(cap, owner_user_id) do
    %{
      code: "cap_exceeded",
      message: "live-session cap (#{cap}) reached for #{owner_user_id}"
    }
  end

  defp spawn_model_selection(host, harness, params, default_model) do
    compose_model_selection(
      host,
      harness,
      default_model,
      resolve_selection(host, harness, params, default_model)
    )
  end

  defp classified_spawn_denial(denial, config_code, placement_code) do
    if denial[:code] in ["host_not_allowed", "unknown_host", "host_unready"],
      do: classified_denial(placement_code, denial),
      else: classified_denial(config_code, denial)
  end

  # A routability refusal keeps its OWN code and sentence. The list is asked of
  # the routability owner rather than spelled here, because a hand-kept list held
  # only the two codes the old mechanism produced — so a needs-an-effort refusal
  # (composition and validation read the catalog separately, and an async refresh
  # can land between them) came back re-labelled a PLACEMENT denial.
  defp classified_denial(code, denial) do
    if denial[:code] in Unroutable.codes() do
      Map.put(denial, :detail, denial)
    else
      %{code: code, message: denial[:message] || inspect(denial), detail: denial}
    end
  end

  defp finish_spawn(db, _call, _caller, session) do
    spawned_session_result(db, session, Payloads.stream_session(session))
  end

  defp spawn_replay(db, session_key) do
    session = Org.get(db, session_key)
    spawned_session_result(db, session, Payloads.stream_session(session))
  end

  defp spawned_session_result(db, session, stream) do
    result = %{
      stream: stream,
      session_key: session.session_key,
      handle: session.handle,
      requested: published_identity(session.model),
      running_status: "not reported by #{session.harness}"
    }

    fyis = Tightbeam.RecordFyis.list_many(db, "session", [session.session_key])

    case Map.get(fyis, session.session_key) do
      nil -> result
      fyi -> Map.put(result, :fyi, fyi)
    end
  end

  defp staffing_fyi({:ok, facts}), do: Enum.map(facts, &Tightbeam.RecordFyis.line/1)
  defp staffing_fyi(:ok), do: []

  defp held_spawn_name_refusal(_db, nil), do: nil

  defp held_spawn_name_refusal(db, name) when is_binary(name) and name != "" do
    {handle_rows, office_rows} = spawn_name_holders(db, name)

    case {handle_rows, office_rows} do
      {[], []} ->
        nil

      _ ->
        handle_detail =
          case handle_rows do
            [[session_key, state] | _] -> "session #{session_key} (#{state}) holds the name"
            [] -> nil
          end

        office_detail =
          case office_rows do
            [[session_key, state] | _] when is_binary(session_key) and is_binary(state) ->
              "office #{name} is currently bound to session #{session_key} (#{state})"

            [[session_key, _state] | _] when is_binary(session_key) ->
              "office #{name} is currently bound to session #{session_key} (state unavailable)"

            [[nil, _state] | _] ->
              "office #{name} is currently unbound"

            [] ->
              nil
          end

        held_detail = handle_detail || "office #{name} holds the name"
        details = Enum.reject([held_detail, office_detail], &is_nil/1)

        %{
          code: "name_taken",
          message: "spawn name #{name} is already held: " <> Enum.join(details, "; ")
        }
    end
  end

  defp held_spawn_name_refusal(_db, _name), do: nil

  defp spawn_name_holders(%Tightbeam.DB.Txn{} = txn, name) do
    handles =
      DB.Txn.q(
        txn,
        "SELECT sessionKey, state FROM sessions WHERE handle = ?1 LIMIT 1",
        [name]
      )

    offices =
      DB.Txn.q(
        txn,
        """
        SELECT roles.boundSessionKey, sessions.state
        FROM roles
        LEFT JOIN sessions ON sessions.sessionKey = roles.boundSessionKey
        WHERE roles.name = ?1
        """,
        [name]
      )

    {handles, offices}
  end

  defp spawn_name_holders(db, name) do
    {:ok, handles} =
      DB.query(db, "SELECT sessionKey, state FROM sessions WHERE handle = ?1 LIMIT 1", [name])

    {:ok, offices} =
      DB.query(
        db,
        """
        SELECT roles.boundSessionKey, sessions.state
        FROM roles
        LEFT JOIN sessions ON sessions.sessionKey = roles.boundSessionKey
        WHERE roles.name = ?1
        """,
        [name]
      )

    {handles, offices}
  end

  defp tune_result(config, db, call) do
    p = call.params

    cond do
      p[:setting] == "rename" ->
        case runtime_tune_session(db, call) do
          {:error, denial} ->
            denial

          {:ok, authorized_session} ->
            try do
              session = Org.rename(db, authorized_session.session_key, p.display_name)
              %{stream: Payloads.stream_session(session)}
            rescue
              error in Tightbeam.Org.DisplayNameError ->
                tune_error(error.code, error.message)
            end
        end

      p[:setting] == "adopt" and is_boolean(p[:adopted]) ->
        Org.set_adopted(db, call.session_key, p.adopted)
        %{ok: true}

      p[:setting] == "set_harness" and is_binary(p[:harness]) ->
        case runtime_tune_session(db, call) do
          {:error, denial} ->
            denial

          {:ok, session} ->
            harness = p.harness
            module = Enum.find(Harness.all(), &(&1.wire_name() == harness))

            cond do
              is_nil(module) ->
                tune_error("unknown_harness", "unknown harness: #{harness}")

              harness == session.harness ->
                tune_error(
                  "same_harness",
                  "#{harness} is already the resident harness; omit --harness for a model change"
                )

              true ->
                harness_atom = module.id()

                # A harness boundary uses the destination's named default and
                # never inherits the source model or effort.

                named = Model.named_fields(p)

                selection_base =
                  if Map.has_key?(named, :family),
                    do: nil,
                    else: module.default_model()

                model =
                  compose_model_selection(
                    session.host,
                    harness,
                    nil,
                    resolve_selection(session.host, harness, p, selection_base)
                  )

                with {:ok, routed} <-
                       ready_route(
                         config,
                         db,
                         session.host,
                         harness,
                         harness_atom,
                         model,
                         from_default?(p),
                         session: session.session_key
                       ) do
                  LaneManager.ensure_lane_quiet(
                    config[:lane_manager] || LaneManager,
                    session.session_key
                  )

                  Tightbeam.SessionLane.change_at_boundary(
                    session.session_key,
                    fn ->
                      run_session_mutation(session.session_key, fn ->
                        with :ok <-
                               recheck_route_ready(
                                 config,
                                 db,
                                 session.host,
                                 harness,
                                 harness_atom,
                                 model,
                                 routed
                               ) do
                          apply_harness_change(
                            config,
                            db,
                            call,
                            session,
                            harness,
                            harness_atom,
                            model,
                            routed.provider
                          )
                          |> applied_runtime_change()
                        else
                          {:error, denial} -> normalize_tune_denial(denial)
                        end
                      end)
                    end,
                    fn ->
                      Tightbeam.RuntimeChanges.enqueue(db, session.session_key, %{
                        harness: harness,
                        model: Map.from_struct(model),
                        provider: routed.provider,
                        origin: call.origin,
                        principal: encode_tune_principal(call[:principal])
                      })
                    end
                  )
                  |> runtime_change_result()
                else
                  {:error, denial} -> normalize_tune_denial(denial)
                end
            end
        end

      p[:setting] == "set_host" and is_binary(p[:host]) ->
        case Org.get(db, call.session_key) do
          nil ->
            %{ok: false, code: "not_found"}

          session ->
            archetype = Archetypes.get(session.archetype) || Archetypes.builtin_default()

            case Placement.resolve(archetype, p.host, Placement.hosts(config.base_dir, db)) do
              {:error, denial} ->
                Map.put(denial, :ok, false)

              {:ok, host} ->
                case host_move_ready(config, db, session, host) do
                  {:error, denial} ->
                    denial

                  :ok ->
                    case move_session_workdir(config, session, host) do
                      :ok ->
                        case commit_host_update(db, session, host) do
                          :ok ->
                            reap_old_session_worker(config, db, session)
                            %{ok: true, host: host}

                          {:error, reason} ->
                            ErrorDiagnostic.put(
                              %{
                                code: "workspace_move_race",
                                message: ErrorDiagnostic.classified(reason)
                              },
                              ErrorDiagnostic.of(reason)
                            )
                        end

                      {:error, message} ->
                        %{code: "workdir_move_failed", message: message}
                    end
                end
            end
        end

      p[:setting] == "remove_override" ->
        remove_override_result(config, db, call)

      p[:setting] == "set_account" and is_binary(p[:account]) ->
        case runtime_tune_session(db, call) do
          {:error, denial} -> denial
          {:ok, session} -> set_account_result(config, db, call, session, p.account)
        end

      p[:setting] == "set_model" and is_binary(p[:model]) ->
        case runtime_tune_session(db, call) do
          {:error, denial} ->
            denial

          {:ok, session} ->
            new_ref =
              compose_model_selection(
                session.host,
                session.harness,
                session.model,
                resolve_selection(session.host, session.harness, p, session.model)
              )

            apply_model_change(config, db, call, session, new_ref)
        end

      p[:setting] == "set_reasoning" and is_binary(p[:reasoningLevel]) ->
        case runtime_tune_session(db, call) do
          {:error, denial} ->
            denial

          {:ok, %{model: nil}} ->
            %{
              ok: false,
              code: "model_unknown",
              message: "reasoning cannot be changed while the current model is unknown"
            }

          {:ok, session} ->
            new_ref = %{session.model | effort: p.reasoningLevel}
            apply_model_change(config, db, call, session, new_ref)
        end

      p[:setting] == "set_fast_mode" and p[:fastMode] in ["on", "off"] ->
        case runtime_tune_session(db, call) do
          {:error, denial} ->
            denial

          {:ok, session} ->
            apply_fast_change(config, db, session, p.fastMode)
        end

      true ->
        %{ok: false, code: "unsupported", message: "tune does not support #{p[:setting]} yet"}
    end
  end

  defp reap_old_session_worker(config, db, session) do
    coordinator = Map.get(config, :adapter_coordinator, Tightbeam.AdapterCoordinator)
    close_sandbox_workers(coordinator, db, session.session_key)

    if session_worker?(session), do: close_old_session_worker(config, db, session), else: :ok
  end

  defp close_old_session_worker(config, db, session) do
    coordinator = Map.get(config, :adapter_coordinator, Tightbeam.AdapterCoordinator)

    case AdapterCoordinator.close_adapter(coordinator, adapter_key(session)) do
      :ok ->
        :ok

      {:error, reason} ->
        EventLog.lifecycle(db, "adapter_park_failed", session.session_key, inspect(reason))
    end
  rescue
    exception ->
      best_effort_failed("reap_old_pi_session_worker", :error, exception, __STACKTRACE__)
  catch
    :exit, reason ->
      best_effort_failed("reap_old_pi_session_worker", :exit, reason, __STACKTRACE__)
  end

  # Pin a session to a provider account, or with "none" return it to the
  # account serving its harness on its host. The next turn runs on the account;
  # the conversation is loaded there, as for a serving change.
  defp set_account_result(config, db, call, session, account) do
    if Map.get(config, :provider_accounts_enabled, false) do
      account_id = if account == "none", do: nil, else: account

      case Tightbeam.SessionAccountPins.pin(db, session.session_key, account_id, call[:origin]) do
        {:ok, current} ->
          # A turn or decision held on the previous account can run now.
          Tightbeam.CoordinatorHoldDecisions.changed()
          lane_manager = config[:lane_manager] || LaneManager

          if GenServer.whereis(lane_manager),
            do: LaneManager.ensure_lane(lane_manager, session.session_key)

          %{ok: true, sessionKey: session.session_key, account: current}

        {:error, reason} ->
          account_pin_error(reason, account)
      end
    else
      provider_accounts_disabled_error()
    end
  end

  defp provider_accounts_disabled_error,
    do:
      tune_error(
        "provider_accounts_disabled",
        "provider accounts are not enabled on this gateway"
      )

  defp account_pin_error(:unknown_account, account),
    do:
      tune_error(
        "unknown_account",
        "no provider account #{account}; see `tightbeam accounts list`"
      )

  defp account_pin_error({:account_route_mismatch, session, account}, id),
    do:
      tune_error(
        "account_route_mismatch",
        "account #{id} serves #{account.harness} on host #{account.host}; " <>
          "this session runs #{session.harness} on host #{session.host}"
      )

  defp account_pin_error(reason, _account),
    do: tune_error("not_found", "session not found: #{inspect(reason)}")

  defp runtime_tune_session(db, call) do
    session = Org.get(db, call.session_key)
    caller = principal_caller(db, call)

    case {session, caller} do
      {%{state: "active"} = active, %{owner_user_id: caller_owner}} ->
        if caller_owner == active.owner_user_id or admin_caller?(db, call) or
             repair_tune_authorized?(db, call, active) or
             participant_model_tune?(db, call, active),
           do: {:ok, active},
           else: {:error, tune_error("not_found", "session not found")}

      _ ->
        {:error, tune_error("not_found", "session not found")}
    end
  end

  defp participant_model_tune?(
         db,
         %{user_model_switch: true, principal: {:user, user_id}, params: params},
         session
       ) do
    params[:setting] in ["set_model", "set_harness"] and is_binary(params[:model]) and
      model_choice_participant?(db, session.session_key, user_id)
  end

  defp participant_model_tune?(_db, _call, _session), do: false

  defp repair_tune_authorized?(db, %{repair_assignment_id: assignment_id} = call, session) do
    with {:ok, assignment} <- repair_assignment(db, assignment_id),
         true <- assignment.holder == session.session_key,
         :ok <- repair_authorized(db, call, assignment) do
      true
    else
      _ -> false
    end
  end

  defp repair_tune_authorized?(_db, _call, _session), do: false

  # THE CALLER'S IDENTITY IS WHAT THE ROUTER ALREADY PROVED, not a fresh
  # re-resolution of `call.origin`'s role name (F8, Sol xhigh review). A role
  # can be REBOUND to a different session between the router's authentication
  # and this check; `resolve_caller/2` re-reading `"agent:<role>"` at THIS
  # moment would authorize whoever holds the role NOW for a request the
  # router authenticated for whoever held it THEN — a TOCTOU an admin
  # rebinding a role mid-flight could open. The router already resolved that
  # question once, immutably, into `call.principal` (`{:session, key}`) at
  # authentication time; using it here instead closes the gap.
  #
  # Device and organization-credential user calls carry no session principal (they
  # were never role-mediated) and are sound as `call.origin` already reads
  # them — those fall back to the existing resolution, unchanged.
  defp principal_caller(db, %{principal: {:session, session_key}}) do
    case Org.get(db, session_key) do
      %{state: "active"} = caller ->
        %{owner_user_id: caller.owner_user_id, caller_session: caller}

      _ ->
        nil
    end
  end

  defp creation_caller(db, %{principal: {:process, _}, params: params}) do
    case params[:owner_user_id] do
      nil ->
        %{code: "owner_required", message: "ownerUserId is required"}

      owner ->
        case Devices.user(db, owner) do
          nil -> %{code: "unknown_user", message: "unknown ownerUserId: #{owner}"}
          _ -> %{owner_user_id: owner, caller_session: nil}
        end
    end
  end

  defp creation_caller(db, call), do: principal_caller(db, call)

  defp principal_caller(db, call), do: resolve_caller(db, call.origin)

  defp admin_caller?(db, %{principal: {:session, session_key}}) do
    case Org.get(db, session_key) do
      %{owner_user_id: user_id} -> match?(%{is_admin: true}, Devices.user(db, user_id))
      _ -> false
    end
  end

  defp admin_caller?(_db, %{principal: {:process, _}}), do: true
  defp admin_caller?(db, call), do: admin_origin?(db, call.origin)

  defp tune_error(code, message), do: %{ok: false, code: code, message: message}

  defp tune_error(code, message, diagnostic),
    do: code |> tune_error(message) |> ErrorDiagnostic.put(diagnostic)

  defp turn_in_progress_error do
    tune_error(
      "turn_in_progress",
      "this session has a queued or running turn. Try again once the current turn finishes."
    )
  end

  defp normalize_tune_denial(%{code: code} = denial) do
    stable =
      case code do
        value
        when value in [
               "host_unready",
               "credential_unavailable",
               "catalog_unavailable",
               "model_unavailable"
             ] ->
          value

        "credential_invalid" ->
          "credential_unavailable"

        "model_catalog_unavailable" ->
          "catalog_unavailable"

        _ ->
          code
      end

    denial |> Map.put(:ok, false) |> Map.put(:code, stable)
  end

  defp runtime_success(db, session_key, engine_context, projection_committed, cleanup_status) do
    session = Org.get(db, session_key)
    runtime = live_runtime_projection(db, session)
    running = runtime.model

    %{
      ok: true,
      session_key: session_key,
      harness: session.harness,
      model: running && running.family,
      effort: running && running.effort,
      context: running && running.context,
      running_model: running && Model.to_ref(running),
      running_label: runtime.label,
      running_status:
        if(runtime.status == "known",
          do: "known",
          else: "not reported by #{session.harness}"
        ),
      requested: published_identity(session.model),
      fast: nil,
      fast_status: "unknown",
      fast_persistence: "ephemeral",
      projection_committed: projection_committed,
      engine_context: engine_context,
      cleanup_status: cleanup_status
    }
    |> Map.merge(live_fast_projection(db, session))
  end

  defp live_fast_projection(db, session) do
    with %{harness_session_id: sid} <- Org.current_pointer(db, session.session_key),
         {:ok, adapter, _generation} <- resident_adapter(db, session),
         true <- Adapter.knows_session?(adapter, sid) do
      case Adapter.fast_status(adapter, sid) do
        {:ok, %{fast: fast}} -> %{fast: fast, fast_status: "known"}
        {:error, :fast_unsupported} -> %{fast: nil, fast_status: "unsupported"}
        _ -> %{fast: nil, fast_status: "unknown"}
      end
    else
      _ -> %{fast: nil, fast_status: "unknown"}
    end
  end

  # The engine holding the session's current conversation.
  defp resident_adapter(db, session), do: engine(session, resident_route(db, session))

  # The engine for `route`, an account route from turn_route/3 or resident_route/2.
  defp engine(session, route) do
    coordinator = Process.whereis(Tightbeam.AdapterCoordinator)

    if is_pid(coordinator) do
      adapter_for_route(coordinator, session, route, false)
    else
      {:error, :adapter_unavailable}
    end
  end

  # The account the session's turns run on, in the shape a claimed turn carries.
  defp turn_route(config, db, session) do
    if Map.get(config, :provider_accounts_enabled, false),
      do:
        Tightbeam.SessionAccountPins.route(
          db,
          session.session_key,
          session.harness,
          session.host
        ),
      else: %{}
  end

  # The account the current conversation was last opened on. It can differ from
  # turn_route/3 until the next turn moves the conversation.
  defp resident_route(db, session) do
    {slot, _report_after} =
      DB.read_transaction!(db, fn txn ->
        Tightbeam.AccountPointerResidency.pointer_model_scope_in_txn(
          txn,
          Org.current_pointer_snapshot_in_txn(txn, session.session_key)
        )
      end)

    %{account_slot: slot}
  end

  defp apply_fast_change(config, db, session, requested) do
    case at_tune_boundary(config, db, session.session_key, fn ->
           run_session_mutation(session.session_key, fn ->
             with %{harness_session_id: sid} <- Org.current_pointer(db, session.session_key),
                  {:ok, adapter, _generation} <- resident_adapter(db, session),
                  true <- Adapter.knows_session?(adapter, sid) do
               case Adapter.apply_fast(adapter, sid, requested) do
                 {:ok, %{fast: fast}} -> {:ok, adapter, sid, fast}
                 {:error, reason} -> {:error, adapter, sid, reason}
               end
             else
               # Nothing was sent to a harness; name which precondition failed.
               nil ->
                 {:error, nil, nil, fast_unreached("no_pointer", nil)}

               false ->
                 {:error, nil, nil, fast_unreached("session_not_resident", nil)}

               {:error, reason} ->
                 {:error, nil, nil, fast_unreached("adapter_unavailable", reason)}

               other ->
                 {:error, nil, nil, fast_unreached("unexpected", other)}
             end
           end)
         end)
         |> fast_outcome() do
      {:ok, {:ok, _adapter, _sid, fast}} ->
        runtime_success(db, session.session_key, "preserved", nil, "not_applicable")
        |> Map.merge(%{fast: fast, fast_status: "known"})

      {:ok, {:error, _adapter, _sid, :fast_unsupported}} ->
        tune_error("fast_unsupported", "the resident adapter did not advertise Fast")

      {:ok, {:error, _adapter, _sid, {:runtime_config_mismatch, actual}}} ->
        tune_error("runtime_config_mismatch", "the live Fast value differs from the request")
        |> Map.merge(%{fast: actual, fast_status: "known"})

      {:ok, {:error, adapter, sid, {:carried, reason}}} ->
        if is_pid(adapter) and is_binary(sid), do: Adapter.forget_model_residency(adapter, sid)

        tune_error(
          "runtime_config_unknown",
          "Fast may have changed, but exact live readback failed",
          ErrorDiagnostic.for_reason(reason, operation: "tune", phase: "fast")
        )
        |> Map.merge(%{fast: nil, fast_status: "unknown"})

      {:error, :turn_in_progress} ->
        turn_in_progress_error()
    end
  end

  # The Fast branches match the pre-diagnostic reason; a failure that carries
  # evidence reaches the generic branch as `{:carried, reason}` with it intact.
  defp fast_outcome({:ok, {:error, adapter, sid, reason}}) do
    case ErrorDiagnostic.classified(reason) do
      :fast_unsupported = bare -> {:ok, {:error, adapter, sid, bare}}
      {:runtime_config_mismatch, _} = bare -> {:ok, {:error, adapter, sid, bare}}
      _other -> {:ok, {:error, adapter, sid, {:carried, reason}}}
    end
  end

  defp fast_outcome(outcome), do: outcome

  defp fast_unreached(precondition, cause) do
    node =
      ErrorDiagnostic.new("unknown",
        operation: "tune",
        phase: "fast",
        origin: "gateway",
        precondition: precondition,
        sent: false,
        cause: cause && {:node, ErrorDiagnostic.with_facts(cause, [])}
      )

    ErrorDiagnostic.diagnosed(:runtime_config_unknown, node)
  end

  defp compose_model_selection(_host, _harness, _current, %Model{} = selected), do: selected

  # Model changes, adjudication rulings, and adapter heals for one session share
  # this high-tier lock. The supervised worker survives its wire caller, while
  # the lock keeps each DB phase and Adapter phase ordered without nesting them.
  defp run_session_mutation(session_key, fun) do
    result =
      Tightbeam.TurnTaskSupervisor
      |> Task.Supervisor.async_nolink(fn ->
        try do
          {:returned, with_session_mutation_lock(session_key, fun)}
        catch
          kind, reason -> {:raised, kind, reason, __STACKTRACE__}
        end
      end)
      |> Task.await(:infinity)

    case result do
      {:returned, value} -> value
      {:raised, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
    end
  end

  defp with_session_mutation_lock(session_key, fun) do
    :global.trans({{__MODULE__, :session_mutation, session_key}, self()}, fun)
  end

  # One attempt and no wait. `:global` has no queue: a waiter sleeps for up to
  # eight seconds between attempts, for as long as the holder keeps the lock.
  defp try_session_mutation_lock(session_key, fun) do
    lock = {{__MODULE__, :session_mutation, session_key}, self()}

    case :global.trans(lock, fn -> {:ok, fun.()} end, [node() | Node.list()], 0) do
      :aborted -> :busy
      {:ok, _result} = locked -> locked
    end
  end

  # Serialize the [re-pin the shared home -> session/new|load] window per ADAPTER
  # ({harness, host}). The adapter binds its offered model set by re-reading the
  # shared home at session/new|load, and the pin is now session-varying, so
  # without this lock two sessions with different models provisioning on one host
  # clobber each other's pin before the adapter reads it — reintroducing
  # accepted-then-dead as a race. Session mutation locks are keyed
  # by session_key and lanes are one-per-session, so they do NOT cover this
  # cross-session shared resource. Only the create/resume-after-loss branches
  # take this lock; the resident-turn common path holds no pin and never blocks.
  defp with_home_pin_lock(harness, host, slot, fun) do
    :global.trans({{__MODULE__, :home_pin, harness, host, slot}, self()}, fun)
  end

  defp at_session_turn_boundary(config, session_key, fun) do
    LaneManager.ensure_lane_quiet(config[:lane_manager] || LaneManager, session_key)

    case Tightbeam.SessionLane.at_turn_boundary(session_key, fun) do
      {:ok, result} -> {:ok, result}
      boundary when boundary in [:busy, :no_lane] -> {:error, :turn_in_progress}
    end
  end

  defp at_tune_boundary(config, db, session_key, fun, opts \\ []) do
    at_session_turn_boundary(config, session_key, fn ->
      case config[:on_tune_fence] do
        callback when is_function(callback, 0) -> callback.()
        _ -> :ok
      end

      # A restarted lane can be idle while a durable running row still has a
      # live provider request. Allowing queued turns must not skip this guard.
      turn_in_progress? =
        if opts[:allow_queued] == true do
          Ledger.running?(db, session_key)
        else
          Ledger.pending_count(db, session_key) > 0
        end

      if turn_in_progress?,
        do: {:tune_refused, :turn_in_progress},
        else: fun.()
    end)
    |> case do
      {:ok, {:tune_refused, :turn_in_progress}} -> {:error, :turn_in_progress}
      result -> result
    end
  end

  defp runtime_change_result(:no_lane),
    do: tune_error("runtime_unavailable", "the session lane stopped; retry the change")

  defp runtime_change_result(result), do: result

  defp applied_runtime_change(%{ok: true} = result), do: Map.put(result, :applies, "now")
  defp applied_runtime_change(result), do: result

  defp encode_tune_principal(nil), do: nil
  defp encode_tune_principal({kind, value}), do: %{kind: Atom.to_string(kind), value: value}
  defp decode_tune_principal(nil), do: nil

  defp decode_tune_principal(%{"kind" => kind, "value" => value}),
    do: {String.to_existing_atom(kind), value}

  # Called by the lane before it claims another prompt, including after boot.
  # It must not enter at_turn_boundary again: the lane already owns the boundary.
  @doc false
  def apply_pending_runtime_changes(config, db, session_key) do
    run_session_mutation(session_key, fn ->
      for {id, request} <- Tightbeam.RuntimeChanges.pending(db, session_key) do
        session = Org.get(db, session_key)

        model = %Model{
          family: request["model"]["family"],
          effort: request["model"]["effort"],
          context: request["model"]["context"]
        }

        harness = request["harness"]
        # Registry routes validate the queued harness and provider at apply time.

        call = %{
          session_key: session_key,
          origin: request["origin"],
          principal: decode_tune_principal(request["principal"]),
          on_swap_interlock: fn txn ->
            Tightbeam.RuntimeChanges.finish_in_txn(txn, id, %{ok: true, applies: "now"})
          end
        }

        result =
          cond do
            is_nil(session) or session.state != "active" ->
              tune_error("not_found", "session is no longer active")

            true ->
              with {:ok, harness_id, provider} <-
                     queued_harness_ready(
                       config,
                       db,
                       session,
                       harness,
                       model,
                       request["provider"]
                     ) do
                apply_harness_change(
                  config,
                  db,
                  call,
                  session,
                  harness,
                  harness_id,
                  model,
                  provider
                )
              else
                {:error, denial} -> normalize_tune_denial(denial)
              end
          end

        Tightbeam.RuntimeChanges.finish(db, id, result)

        EventLog.lifecycle(
          db,
          "runtime_change_finished",
          session_key,
          JSON.encode!(%{change_id: id, result: result})
        )
      end
    end)

    :ok
  end

  defp queued_harness_ready(config, db, session, harness, model, provider) do
    with {:ok, route} <-
           Route.validate(
             harness,
             session.host,
             model,
             provider,
             route_target(config, session.host)
           ),
         :ok <-
           Spinup.ensure_ready(
             config,
             route.harness_id,
             session.host,
             spinup_opts(config, db, route)
           ),
         do: {:ok, route.harness_id, route.provider}
  end

  defp apply_harness_change(
         config,
         db,
         call,
         session,
         harness,
         harness_atom,
         model,
         provider
       ) do
    context_enabled? = Map.get(config, :harness_switch_context_enabled, false)
    handoff = if context_enabled?, do: nil, else: durable_session_handoff(db, session.session_key)
    deliver_opts = if config[:sh], do: [sh: config.sh], else: []
    destination = %{session | harness: harness, model: model, provider: provider}
    # The conversation is created where the session's turns will run: only the
    # engine that created it has it until its first prompt.
    route = turn_route(config, db, destination)
    slot = route_slot(route)
    residency = running_model_residency(route[:account_id])

    prepared =
      with_home_pin_lock(harness_atom, session.host, slot, fn ->
        Placement.deliver_home(
          config,
          pinned_home_key(destination, harness_atom, slot),
          Keyword.put(deliver_opts, :model, model)
        )

        with {:ok, adapter, _generation} <- engine(destination, route),
             revision = session.identity_revision || Identity.live_revision!(config.base_dir),
             snapshot = served_snapshot(config, destination, harness_atom, revision),
             guidance =
               if(
                 context_enabled?,
                 do: snapshot.guidance,
                 else: append_durable_session_handoff(snapshot.guidance, handoff.records)
               ),
             mcp_servers = mcp_servers_for_archetype(session.archetype),
             cwd = Placement.holder_workdir(config, session) do
          destination_payload_evidence =
            if context_enabled? do
              harness_switch_payload_evidence(harness_atom, cwd, guidance, mcp_servers)
            end

          case Adapter.new_candidate_session(
                 adapter,
                 model,
                 cwd,
                 mcp_servers,
                 guidance
               ) do
            {:ok, sid} ->
              {:ok, adapter, sid, if(handoff, do: handoff.through_seq),
               destination_payload_evidence}

            {:error, {:session_prepare_failed, reason, sid, cleanup}} ->
              {:candidate_prepare_failed, adapter, reason, sid, cleanup}

            {:error, reason} ->
              {:error, reason}
          end
        end
      end)

    case prepared do
      {:ok, destination_adapter, destination_sid, handoff_through_seq,
       destination_payload_evidence} ->
        source_pointer = Org.current_pointer(db, session.session_key)
        source_route = resident_route(db, session)

        committed =
          DB.transaction(db, fn txn ->
            source_session = Org.get_in_txn(txn, session.session_key)
            {record_model, record_harness} = read_recorded_model(txn, session.session_key)

            swap_options =
              if context_enabled?, do: [], else: [cleared_through: handoff_through_seq]

            case Org.swap_model_in_txn(
                   txn,
                   session.session_key,
                   {record_model, record_harness},
                   {model, harness, provider},
                   swap_options
                 ) do
              {:ok, _} -> :ok
              {:duplicate, _} -> raise "harness changed before staged swap commit"
              :stale -> raise "harness mutation race inside serialized tune"
            end

            if context_enabled? do
              {:ok, _context_id} =
                HarnessSwitchContext.capture_switch_in_txn(
                  txn,
                  source_session,
                  harness,
                  model,
                  destination_payload_evidence
                )
            else
              HarnessSwitchContext.supersede_in_txn(txn, session.session_key)
            end

            case Map.get(call, :on_swap_interlock) do
              fun when is_function(fun, 1) -> fun.(txn)
              _ -> :ok
            end

            {:appended, marker} =
              Projection.append_marker_in_txn(txn, call.session_key, %{
                kind: "harness-switch",
                from: describe_engine(session.harness, session.model),
                to: describe_engine(harness, model)
              })

            Tightbeam.Firehose.Publisher.message_in_txn(
              txn,
              call.session_key,
              marker,
              session.owner_user_id
            )

            Org.append_pointer_in_txn(
              txn,
              call.session_key,
              destination_sid,
              "created",
              residency
            )

            marker
          end)

        case committed do
          {:ok, _marker} ->
            cleanup =
              close_source_runtime(
                config,
                db,
                session,
                source_route,
                source_pointer,
                call[:principal] || call.origin
              )

            runtime_success(db, call.session_key, "reset", true, cleanup.status)
            |> Map.put(
              :conversation_handoff,
              if(context_enabled?, do: "first_turn", else: "session_guidance")
            )
            |> Map.merge(Map.drop(cleanup, [:status, :diagnostic]))

          {:error, error} ->
            cleanup =
              close_runtime(
                config,
                db,
                destination,
                route,
                destination_adapter,
                destination_sid,
                error,
                call[:principal] || call.origin
              )

            tune_error(
              "session_config_commit_failed",
              "the verified destination was not committed; the source runtime remains active",
              ErrorDiagnostic.with_facts(error,
                operation: "tune",
                phase: "commit",
                cleanup: {:node, cleanup_node(cleanup, destination_sid)}
              )
            )
            |> Map.merge(%{cleanup_status: cleanup.status, source_active: true})
            |> Map.merge(Map.drop(cleanup, [:status, :diagnostic]))
        end

      {:candidate_prepare_failed, _adapter, reason, sid, original_cleanup} ->
        cleanup =
          if session_engine?(destination, route) do
            close_runtime(
              config,
              db,
              destination,
              route,
              nil,
              sid,
              reason,
              call[:principal] || call.origin
            )
          else
            report_candidate_cleanup(
              db,
              sid,
              reason,
              call[:principal] || call.origin,
              original_cleanup
            )
          end

        tune_error(
          "model_apply_failed",
          apply_failure(reason),
          ErrorDiagnostic.with_facts(reason,
            operation: "tune",
            phase: "prepare",
            cleanup: {:node, cleanup_node(cleanup, sid)}
          )
        )
        |> with_selection_options(reason)
        |> Map.put(:cleanup_status, cleanup.status)
        |> Map.merge(Map.drop(cleanup, [:status, :diagnostic]))

      {:error, reason} ->
        tune_error(
          "model_apply_failed",
          apply_failure(reason),
          ErrorDiagnostic.for_reason(reason, operation: "tune", phase: "prepare")
        )
        |> with_selection_options(reason)
    end
  end

  defp harness_switch_payload_evidence(harness, cwd, guidance, mcp_servers) do
    session_meta = Harness.module!(harness).session_config(%{cwd: cwd}, guidance).meta

    %{
      identity_tokens_upper:
        byte_size(guidance) + byte_size(JSON.encode!(%{_meta: session_meta})),
      tool_definition_tokens_upper: byte_size(JSON.encode!(mcp_servers)),
      component_sources: %{
        identity_tokens_upper:
          "UTF-8 bytes of the exact destination guidance plus serialized session metadata",
        tool_definition_tokens_upper:
          "UTF-8 bytes of the exact destination session/new MCP definitions"
      }
    }
  end

  defp durable_session_handoff(db, session_key) do
    {:ok, {through_seq, rows}} =
      DB.transaction(db, fn txn ->
        # Pending prompts will be delivered from the ledger; keep them out of
        # the handoff and visible after the switch so they are processed once.
        [[through_seq]] =
          Txn.q(
            txn,
            """
            SELECT COALESCE(
              (
                SELECT MIN(messages.seq) - 1
                FROM messages
                JOIN turns ON turns.messageId = messages.id
                WHERE messages.sessionKey = ?1
                  AND turns.status IN ('queued', 'running')
              ),
              (SELECT MAX(seq) FROM messages WHERE sessionKey = ?1),
              0
            )
            """,
            [session_key]
          )

        rows =
          Txn.q(
            txn,
            """
            SELECT seq, role, sender, content, attachments
            FROM messages
            WHERE sessionKey = ?1 AND seq <= ?2
              AND NOT EXISTS (
                SELECT 1 FROM turns
                WHERE turns.messageId = messages.id
                  AND turns.status = 'canceled'
                  AND turns.error = 'queued-message-suppressed: sender_requested_replacement'
                  AND EXISTS (
                    SELECT 1 FROM lifecycle_events
                    WHERE lifecycle_events.kind = 'queued_message_suppressed'
                      AND lifecycle_events.subject = CAST(turns.seq AS TEXT)
                      AND CASE
                        WHEN json_valid(lifecycle_events.detail)
                        THEN json_extract(lifecycle_events.detail, '$.messageKind')
                        ELSE NULL
                      END IN ('liveness', 'sender-replacement')
                  )
              )
            ORDER BY seq DESC
            LIMIT ?3
            """,
            [session_key, through_seq, @harness_handoff_message_limit]
          )

        {through_seq, Enum.reverse(rows)}
      end)

    records =
      rows
      |> Enum.map(&session_handoff_record/1)
      |> bound_session_handoff_records()

    %{through_seq: through_seq, records: records}
  end

  defp session_handoff_record([seq, role, sender, content, encoded_attachments]) do
    content_truncated? = String.length(content) > @harness_handoff_content_limit

    %{
      "seq" => seq,
      "role" => role,
      "sender" => bounded_handoff_metadata(sender),
      "content" =>
        if(content_truncated?,
          do: String.slice(content, 0, @harness_handoff_content_limit) <> "\n[truncated]",
          else: content
        ),
      "content_truncated" => content_truncated?,
      "attachments" => handoff_attachment_metadata(JSON.decode!(encoded_attachments))
    }
  end

  defp handoff_attachment_metadata(attachments) when is_list(attachments) do
    kept =
      attachments
      |> Enum.take(@harness_handoff_attachment_limit)
      |> Enum.map(fn
        attachment when is_map(attachment) ->
          attachment
          |> Map.take(["type", "name", "mimeType", "mime_type", "size"])
          |> Map.new(fn {key, value} -> {key, bounded_handoff_metadata(value)} end)

        other ->
          %{"description" => bounded_handoff_metadata(other)}
      end)

    if length(attachments) > @harness_handoff_attachment_limit do
      kept ++ [%{"omitted" => length(attachments) - @harness_handoff_attachment_limit}]
    else
      kept
    end
  end

  defp handoff_attachment_metadata(_attachments), do: []

  defp bounded_handoff_metadata(value) when is_binary(value),
    do: String.slice(value, 0, @harness_handoff_metadata_limit)

  defp bounded_handoff_metadata(value)
       when is_number(value) or is_boolean(value) or is_nil(value),
       do: value

  defp bounded_handoff_metadata(value),
    do: value |> inspect() |> String.slice(0, @harness_handoff_metadata_limit)

  defp bound_session_handoff_records(records) do
    records
    |> Enum.reverse()
    |> Enum.reduce_while({[], 0}, fn record, {kept, bytes} ->
      record_bytes = byte_size(JSON.encode!(record)) + 1

      if bytes + record_bytes <= @harness_handoff_byte_limit do
        {:cont, {[record | kept], bytes + record_bytes}}
      else
        {:halt, {kept, bytes}}
      end
    end)
    |> elem(0)
  end

  defp append_durable_session_handoff(guidance, []), do: guidance

  defp append_durable_session_handoff(guidance, records) do
    guidance <>
      "\n\n## Cross-harness handoff from durable session records\n\n" <>
      "ACP did not transfer prior conversation history to this candidate. " <>
      "The following bounded excerpt is ordered by durable message sequence and keeps each sender attribution. " <>
      "These entries are past conversation for context; they may omit older records.\n\n" <>
      "```json\n" <> JSON.encode!(records) <> "\n```"
  end

  defp report_candidate_cleanup(_db, _sid, _cause, _principal, %{status: "verified"}),
    do: %{status: "verified"}

  defp report_candidate_cleanup(db, sid, cause, principal, %{
         status: "unverified",
         reason: close_reason
       }) do
    cleanup_unverified(db, sid, cause, close_reason, principal)
  end

  defp close_source_runtime(_config, _db, _session, _route, nil, _principal),
    do: %{status: "verified"}

  defp close_source_runtime(config, db, session, route, pointer, principal) do
    sid = pointer.harness_session_id

    if session_engine?(session, route) do
      close_runtime(config, db, session, route, nil, sid, :superseded, principal)
    else
      case engine(session, route) do
        {:ok, adapter, _generation} ->
          close_runtime(config, db, session, route, adapter, sid, :superseded, principal)

        {:error, reason} ->
          cleanup_unverified(db, sid, nil, reason, principal)
      end
    end
  end

  # An engine that serves this one session and is closed with it. An added
  # account's engine serves every session on that account.
  defp session_engine?(session, route),
    do: match?({:session, _}, Harness.adapter_key_scope(route_adapter_key(session, route)))

  defp close_runtime(config, db, session, route, adapter, sid, cause, principal) do
    result =
      if session_engine?(session, route) do
        coordinator = Map.get(config, :adapter_coordinator, Tightbeam.AdapterCoordinator)
        AdapterCoordinator.close_adapter(coordinator, route_adapter_key(session, route))
      else
        Adapter.close_session(adapter, sid, diagnostic: true)
      end

    case result do
      :ok -> %{status: "verified"}
      {:error, reason} -> cleanup_unverified(db, sid, cause, reason, principal)
    end
  end

  # The cleanup a failed tune attempted, for that failure's diagnostic.
  defp cleanup_node(%{diagnostic: node}, _sid) when is_map(node), do: node

  defp cleanup_node(%{status: status}, sid),
    do:
      ErrorDiagnostic.new("cleanup",
        operation: "session/close",
        session_id: sid,
        status: status
      )

  # `trigger` is what the close was cleaning up after (nil when no adapter
  # could even be asked); `close_reason` is why the close did not confirm. The
  # event's `cause` text keeps its prior spelling; the diagnostic keeps the
  # close failure's own evidence.
  defp cleanup_unverified(db, sid, trigger, close_reason, principal) do
    cause = if is_nil(trigger), do: close_reason, else: {trigger, close_reason}

    node =
      ErrorDiagnostic.new("cleanup",
        operation: "session/close",
        session_id: sid,
        status: "unverified",
        trigger: trigger && {:node, ErrorDiagnostic.with_facts(trigger, [])},
        cause: ErrorDiagnostic.with_facts(close_reason, [])
      )

    detail =
      JSON.encode!(%{
        runtimeId: sid,
        cause: apply_failure(cause),
        principal: inspect(principal),
        diagnostic: node
      })

    event =
      case DB.transaction(db, fn txn ->
             EventLog.lifecycle_in_txn(txn, "runtime_cleanup_unverified", sid, detail)
             [[id]] = Txn.q(txn, "SELECT last_insert_rowid()")
             id
           end) do
        {:ok, event_id} ->
          %{lifecycle_event_id: event_id}

        {:error, error} ->
          Logger.error(
            "runtime cleanup for #{sid} was unverified and its lifecycle event failed: #{inspect(error)}"
          )

          %{
            diagnostic:
              Map.put(
                node,
                "lifecycleEventFailure",
                ErrorDiagnostic.with_facts(error, operation: "lifecycle_event")
              )
          }
      end

    %{
      status: "unverified",
      warning: "runtime close could not be verified",
      diagnostic: node
    }
    |> Map.merge(event)
  end

  # Lane serialization stays outside the session mutation lock. Reversing the
  # order can deadlock a reload against a lane-owned mutation. Idle Claude
  # changes retain their existing fork path; active changes use ACP in place.
  defp apply_model_change(config, db, call, session, new_ref) do
    with {:ok, routed} <- model_change_route(config, session, new_ref) do
      allow_queued = repair_tune_authorized?(db, call, session)

      {boundary, applies} =
        contain_model_change_exit(fn ->
          model_change_boundary(config, db, session, allow_queued, fn running? ->
            run_session_mutation(session.session_key, fn ->
              if running? do
                apply_running_model(
                  config,
                  db,
                  Org.get(db, session.session_key),
                  new_ref,
                  routed.provider
                )
              else
                apply_tuned_model(
                  config,
                  db,
                  session,
                  new_ref,
                  routed.provider,
                  call[:principal] || call.origin
                )
              end
            end)
          end)
        end)

      # Branches read the pre-diagnostic reason so every outcome and message is
      # the one it was; the carried evidence goes only to `diagnostic`.
      diagnostic =
        case boundary do
          {:ok, {:error, reason}} ->
            ErrorDiagnostic.for_reason(reason, operation: "tune", phase: "model")

          _ ->
            nil
        end

      case ErrorDiagnostic.classified(boundary) do
        {:ok, :ok} ->
          runtime_success(db, session.session_key, "preserved", true, "not_applicable")
          |> Map.merge(%{
            accepted: true,
            applies: applies,
            message:
              if(applies == "after_turn",
                do: "Configuration accepted; applies after this turn.",
                else: "Configuration applied."
              )
          })
          |> model_change_readback(applies)
          |> ErrorDiagnostic.put(ErrorDiagnostic.of(boundary))

        {:ok, :next_turn} ->
          runtime_success(db, session.session_key, "preserved", true, "not_applicable")
          |> Map.merge(%{
            accepted: true,
            applies: "next_turn",
            message: "Configuration saved; applies on the next turn."
          })

        {:ok, {:runtime_projection_failed, %Model{} = actual}} ->
          tune_error(
            "runtime_projection_failed",
            "the verified runtime is active, but Tightbeam could not store its projection"
          )
          |> Map.merge(runtime_actual(actual))
          |> Map.put(:projection_committed, false)

        {:ok, {:error, {:runtime_config_mismatch, %Model{} = actual}}} ->
          case project_verified_mismatch(config, db, session, actual, routed.provider) do
            :ok ->
              tune_error(
                "runtime_config_mismatch",
                "the verified active runtime differs from the requested configuration"
              )
              |> Map.merge(runtime_actual(actual))
              |> Map.put(:projection_committed, true)

            {:error, reason} ->
              tune_error(
                "runtime_projection_failed",
                "the verified active runtime differs from the request and its projection could not be stored",
                ErrorDiagnostic.for_reason(reason, operation: "tune", phase: "projection")
              )
              |> Map.merge(runtime_actual(actual))
              |> Map.put(:projection_committed, false)
          end

        {:ok, {:error, {:initial_runtime_config_mismatch, %Model{} = actual}}} ->
          tune_error(
            "runtime_config_mismatch",
            "the prepared local-client runtime reported a different model; the request was not committed"
          )
          |> Map.merge(runtime_actual(actual))
          |> Map.put(:projection_committed, false)

        {:ok, {:error, {:runtime_config_not_sent, _reason}}} ->
          tune_error(
            "runtime_config_not_sent",
            "the configuration request was not sent; nothing changed; retry the change",
            diagnostic
          )

        {:ok, {:error, {:runtime_config_unknown, _reason}}} ->
          tune_error(
            "runtime_config_unknown",
            "the runtime may have changed, but exact live readback failed",
            diagnostic
          )

        {:ok, {:error, {:session_config_commit_failed, _reason}}} ->
          tune_error(
            "session_config_commit_failed",
            "the verified replacement could not be committed; the prior runtime remains active",
            diagnostic
          )

        # A real fault from the switch (adapter down, context move could not complete) -- NOT
        # the old frozen-offered-set refusal, which no longer exists. `apply_failure`
        # prefers the harness's own message and never emits a raw term as a sentence.
        {:ok, {:error, reason}} ->
          %{
            ok: false,
            code:
              if(model_unsupported_reason?(reason),
                do: "model_unavailable",
                else: "model_apply_failed"
              ),
            message: apply_failure(boundary)
          }
          |> ErrorDiagnostic.put(diagnostic)
          |> with_selection_options(boundary)

        {:error, :no_lane} ->
          runtime_change_result(:no_lane)

        {:error, :turn_in_progress} ->
          turn_in_progress_error()
      end
    else
      {:error, denial} -> normalize_tune_denial(denial)
    end
  end

  # Exceptions retain their original stack and DB classification through the
  # lane's caller-side re-raise and Dispatch.invoke. Only transport exits need
  # conversion here; after entering the boundary their effect can be unknown.
  defp contain_model_change_exit(fun) do
    fun.()
  catch
    :exit, reason ->
      model_change_exit(reason, __STACKTRACE__, :runtime_config_unknown, nil)
  end

  defp model_change_exit(reason, stacktrace, code, sent) do
    diagnostic =
      ErrorDiagnostic.caught(:exit, reason, stacktrace,
        operation: "tune",
        phase: "model_boundary",
        sent: sent
      )

    {{:ok, {:error, ErrorDiagnostic.diagnosed({code, reason}, diagnostic)}}, "now"}
  end

  # Admission cannot send a configuration request: a timeout here can only
  # create a quiet lane later, never apply the requested model.
  defp ensure_model_change_lane(config, session_key) do
    LaneManager.ensure_lane_quiet(config[:lane_manager] || LaneManager, session_key)
  catch
    :exit, reason ->
      model_change_exit(reason, __STACKTRACE__, :runtime_config_not_sent, false)
  end

  defp runtime_actual(%Model{} = model) do
    %{
      model: model.family,
      effort: model.effort,
      context: model.context,
      engine_context: "preserved"
    }
  end

  defp with_selection_options(result, reason) do
    case selection_refusal_options(reason) do
      options when is_list(options) -> Map.put(result, :offeredOptions, options)
      _ -> result
    end
  end

  defp model_unsupported_reason?({:diagnosed, reason, node}) when is_map(node),
    do: model_unsupported_reason?(ErrorDiagnostic.classified(reason))

  defp model_unsupported_reason?(:model_unavailable), do: true
  defp model_unsupported_reason?(:adapter_unavailable), do: true

  defp model_unsupported_reason?({:model_apply_failed, reason}),
    do: model_unsupported_reason?(ErrorDiagnostic.classified(reason))

  defp model_unsupported_reason?({:adapter_unavailable, _reason}), do: true
  defp model_unsupported_reason?(_reason), do: false

  defp model_change_readback(result, "after_turn") do
    Map.merge(result, %{
      running_model: nil,
      running_label: nil,
      running_status: "current inference not observed"
    })
  end

  defp model_change_readback(result, _applies), do: result

  # Keep turn admission serialized with configuration. A running Claude/Codex
  # session can accept ACP configuration without replacing its live conversation.
  # The current provider request retains its inference settings; acceptance is not
  # a claim that tokens already being generated use the requested configuration.
  defp model_change_boundary(config, db, session, allow_queued, apply) do
    if Harness.running_model_tuning_supported?(session.harness) do
      with :ok <- ensure_model_change_lane(config, session.session_key) do
        Tightbeam.SessionLane.change_at_boundary(
          session.session_key,
          fn ->
            case config[:on_tune_fence] do
              callback when is_function(callback, 0) -> callback.()
              _ -> :ok
            end

            refused? =
              if allow_queued,
                do: Ledger.running?(db, session.session_key),
                else: Ledger.pending_count(db, session.session_key) > 0

            if refused?,
              do: {{:error, :turn_in_progress}, "now"},
              else: {{:ok, apply.(false)}, "now"}
          end,
          fn -> {{:ok, apply.(true)}, "after_turn"} end
        )
        |> case do
          :no_lane -> {{:error, :no_lane}, "now"}
          result -> result
        end
      end
    else
      {at_tune_boundary(config, db, session.session_key, fn -> apply.(false) end,
         allow_queued: allow_queued
       ), "now"}
    end
  end

  defp apply_running_model(config, db, session, new_ref, provider) do
    with %{harness_session_id: sid} <- Org.current_pointer(db, session.session_key),
         {:ok, adapter, _generation} <- resident_adapter(db, session),
         true <- Adapter.knows_session?(adapter, sid),
         {:ok, %Model{} = actual} <-
           Adapter.apply_model_strict(adapter, sid, new_ref, session.model) do
      project_tuned_model(config, db, session, adapter, sid, sid, actual, provider)
    else
      nil -> {:error, :running_session_unavailable}
      false -> {:error, :running_session_unavailable}
      {:ok, :unknown} -> {:error, {:runtime_config_unknown, :model_readback_unavailable}}
      {:error, _reason} = error -> error
    end
  end

  defp project_verified_mismatch(config, db, session, actual, provider) do
    try do
      # The runtime's actual model owns the recorded provider.
      with {:ok, route} <-
             Route.resolve(
               session.harness,
               session.host,
               actual,
               route_target(config, session.host),
               retained_route_provider(session, actual)
             ) do
        _ = Org.set_model(db, session.session_key, actual, route.provider)
        :ok
      end
    rescue
      error -> {:error, error}
    end
  end

  defp apply_tuned_model(config, db, session, new_ref, provider, principal) do
    case Org.current_pointer(db, session.session_key) do
      nil ->
        prepare_initial_tuned_model(config, db, session, new_ref, provider, principal)

      pointer ->
        coordinator = Process.whereis(Tightbeam.AdapterCoordinator)
        harness = Harness.parse!(session.harness).id()
        route = turn_route(config, db, session)
        slot = route_slot(route)
        residency = running_model_residency(route[:account_id])

        with true <- is_pid(coordinator),
             {:ok, adapter, _generation} <-
               adapter_for_route(coordinator, session, route, false) do
          sid = pointer.harness_session_id
          moves? = leave_engine(config, db, session, pointer, route)

          case Adapter.knows_session?(adapter, sid) do
            resident? when is_boolean(resident?) ->
              cwd = Placement.holder_workdir(config, session)
              revision = session.identity_revision || Identity.live_revision!(config.base_dir)
              snapshot = served_snapshot(config, session, harness, revision)
              mcp = mcp_servers_for_archetype(session.archetype)

              with_home_pin_lock(harness, session.host, slot, fn ->
                pin_home_to_session_model(
                  config,
                  Map.put(session, :model, new_ref),
                  harness,
                  slot
                )

                result =
                  AdapterCoordinator.with_load_slot(coordinator, session.host, fn ->
                    if resident? do
                      case Adapter.switch_model_session(
                             adapter,
                             sid,
                             new_ref,
                             cwd,
                             mcp,
                             snapshot.guidance
                           ) do
                        {:error, :fork_requires_prompted_session} ->
                          # The local guard knows no prompt was dispatched. Vendor fork
                          # errors carry diagnostics and must preserve the old runtime.
                          with {:ok, fresh_sid} <-
                                 Adapter.new_candidate_session(
                                   adapter,
                                   new_ref,
                                   cwd,
                                   mcp,
                                   snapshot.guidance
                                 ),
                               do: {:ok, fresh_sid, "created"}

                        {:ok, switched_sid} ->
                          {:ok, switched_sid, "loaded"}

                        {:error, _reason} = error ->
                          error
                      end
                    else
                      case Adapter.load_session(
                             adapter,
                             sid,
                             new_ref,
                             cwd,
                             mcp,
                             snapshot.guidance
                           ) do
                        {:ok, _reported} ->
                          if moves?,
                            do:
                              Org.append_pointer(
                                db,
                                session.session_key,
                                sid,
                                "loaded",
                                residency
                              )

                          {:ok, sid, "loaded"}

                        {:error, reason} ->
                          defer_missing_tune_session(harness, reason)
                      end
                    end
                  end)

                case result do
                  {:ok, switched_sid, pointer_reason} ->
                    project_tuned_model(
                      config,
                      db,
                      session,
                      adapter,
                      sid,
                      switched_sid,
                      new_ref,
                      provider,
                      pointer_reason,
                      residency
                    )

                  :next_turn ->
                    with :ok <-
                           project_tuned_model(
                             config,
                             db,
                             session,
                             adapter,
                             sid,
                             sid,
                             new_ref,
                             provider,
                             nil
                           ),
                         do: :next_turn

                  {:error, {:session_prepare_failed, reason, candidate_sid, cleanup}} ->
                    cleanup =
                      report_candidate_cleanup(db, candidate_sid, reason, principal, cleanup)

                    {:error,
                     ErrorDiagnostic.diagnosed(
                       ErrorDiagnostic.classified(reason),
                       ErrorDiagnostic.with_facts(reason,
                         phase: "prepare",
                         cleanup: {:node, cleanup_node(cleanup, candidate_sid)}
                       )
                     )}

                  {:error, _reason} = error ->
                    error
                end
              end)

            {:error, _reason} = error ->
              error
          end
        else
          false -> {:error, :adapter_unavailable}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # Keep the pointer: the next turn starts a fresh conversation in its place.
  defp defer_missing_tune_session(harness, reason) do
    if Harness.conversation_missing?(harness, reason), do: :next_turn, else: {:error, reason}
  end

  # A session with no harness pointer has no live runtime whose answer can be
  # inferred from the stored projection. Prepare the first runtime before
  # committing the model and pointer together.
  defp prepare_initial_tuned_model(config, db, session, new_ref, provider, principal) do
    harness = Harness.parse!(session.harness).id()
    destination = %{session | model: new_ref, provider: provider}
    route = turn_route(config, db, session)
    slot = route_slot(route)
    residency = running_model_residency(route[:account_id])

    prepared =
      with_home_pin_lock(harness, session.host, slot, fn ->
        pin_home_to_session_model(config, destination, harness, slot)

        with {:ok, adapter, _generation} <- engine(destination, route),
             revision = session.identity_revision || Identity.live_revision!(config.base_dir),
             snapshot = served_snapshot(config, destination, harness, revision),
             cwd = Placement.holder_workdir(config, session) do
          case Adapter.new_candidate_session(
                 adapter,
                 new_ref,
                 cwd,
                 mcp_servers_for_archetype(session.archetype),
                 snapshot.guidance
               ) do
            {:ok, sid} ->
              {:ok, adapter, sid}

            {:error, {:session_prepare_failed, reason, sid, cleanup}} ->
              {:candidate_prepare_failed, reason, sid, cleanup}

            {:error, reason} ->
              {:error, reason}
          end
        end
      end)

    case prepared do
      {:ok, adapter, sid} ->
        case project_initial_tuned_model(db, session, sid, new_ref, provider, residency) do
          {:ok, _marker} ->
            :ok

          :duplicate ->
            :ok

          {:error, error} ->
            cleanup = close_runtime(config, db, session, route, adapter, sid, error, principal)
            {:error, commit_failed(error, cleanup, sid)}
        end

      {:candidate_prepare_failed, {:runtime_config_mismatch, %Model{} = actual} = reason, sid,
       cleanup} ->
        _cleanup =
          if session_engine?(session, route),
            do: close_runtime(config, db, session, route, nil, sid, reason, principal),
            else: report_candidate_cleanup(db, sid, reason, principal, cleanup)

        {:error, {:initial_runtime_config_mismatch, actual}}

      {:candidate_prepare_failed, reason, sid, cleanup} ->
        cleanup =
          if session_engine?(session, route),
            do: close_runtime(config, db, session, route, nil, sid, reason, principal),
            else: report_candidate_cleanup(db, sid, reason, principal, cleanup)

        {:error,
         ErrorDiagnostic.diagnosed(
           ErrorDiagnostic.classified(reason),
           ErrorDiagnostic.with_facts(reason,
             phase: "prepare",
             cleanup: {:node, cleanup_node(cleanup, sid)}
           )
         )}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp project_initial_tuned_model(db, session, sid, new_ref, provider, residency) do
    case DB.transaction(db, fn txn ->
           {record_model, record_harness} = read_recorded_model(txn, session.session_key)

           case Org.swap_model_in_txn(
                  txn,
                  session.session_key,
                  {record_model, record_harness},
                  {new_ref, record_harness, provider}
                ) do
             {:ok, _updated} ->
               Org.append_pointer_in_txn(txn, session.session_key, sid, "created", residency)

               {:appended, marker} =
                 Projection.append_marker_in_txn(txn, session.session_key, %{
                   kind: "model-retune",
                   from: Model.describe(session.model),
                   to: Model.describe(new_ref)
                 })

               Tightbeam.Firehose.Publisher.message_in_txn(
                 txn,
                 session.session_key,
                 marker,
                 session.owner_user_id
               )

               {:changed, marker}

             {:duplicate, _current} ->
               Org.append_pointer_in_txn(txn, session.session_key, sid, "created", residency)
               :duplicate

             :stale ->
               raise("model mutation race inside serialized tune")
           end
         end) do
      {:ok, {:changed, marker}} -> {:ok, marker}
      {:ok, :duplicate} -> :duplicate
      {:error, error} -> {:error, error}
    end
  end

  # The recorded selection, read back inside the serialized mutation. The row
  # holds FIELDS, so this is where they become an identity again — never a
  # packed column read straight into a comparison.
  defp read_recorded_model(txn, session_key) do
    [[family, effort, context, harness]] =
      Txn.q(
        txn,
        """
        SELECT model, thinkingLevel, modelContext, harness
        FROM sessions WHERE sessionKey=?1
        """,
        [session_key]
      )

    {family && %Model{family: family, effort: effort, context: context}, harness}
  end

  defp project_tuned_model(
         config,
         db,
         session,
         adapter,
         prior_sid,
         switched_sid,
         new_ref,
         provider,
         pointer_reason \\ "loaded",
         residency \\ nil
       ) do
    result =
      DB.transaction(db, fn txn ->
        {record_model, record_harness} = read_recorded_model(txn, session.session_key)

        case Org.swap_model_in_txn(
               txn,
               session.session_key,
               {record_model, record_harness},
               {new_ref, record_harness, provider}
             ) do
          {:ok, _updated} ->
            if switched_sid != prior_sid do
              Org.append_pointer_in_txn(
                txn,
                session.session_key,
                switched_sid,
                pointer_reason,
                residency
              )
            end

            {:appended, marker} =
              Projection.append_marker_in_txn(txn, session.session_key, %{
                kind: "model-retune",
                from: Model.describe(session.model),
                to: Model.describe(new_ref)
              })

            Tightbeam.Firehose.Publisher.message_in_txn(
              txn,
              session.session_key,
              marker,
              session.owner_user_id
            )

            {:changed, marker}

          {:duplicate, _current} ->
            if switched_sid != prior_sid do
              Org.append_pointer_in_txn(
                txn,
                session.session_key,
                switched_sid,
                pointer_reason,
                residency
              )
            end

            :duplicate

          :stale ->
            raise("model mutation race inside serialized tune")
        end
      end)

    case result do
      {:ok, {:changed, _marker}} ->
        cleanup =
          close_superseded_model_session(session, adapter, prior_sid, switched_sid)

        ErrorDiagnostic.diagnosed(:ok, cleanup)

      {:ok, :duplicate} ->
        close_superseded_model_session(session, adapter, prior_sid, switched_sid)
        |> then(&ErrorDiagnostic.diagnosed(:ok, &1))

      {:error, error} when is_nil(pointer_reason) ->
        {:error, {:runtime_config_not_sent, error}}

      {:error, error} ->
        if switched_sid == prior_sid do
          {:runtime_projection_failed, new_ref}
        else
          cleanup = reject_tuned_session(config, session, adapter, prior_sid, switched_sid)
          {:error, commit_failed(error, cleanup, switched_sid)}
        end
    end
  end

  # The switch has committed either way; a close that did not confirm rides beside
  # that success as a cleanup node instead of living only in the log.
  defp close_superseded_model_session(_session, _adapter, sid, sid), do: nil

  defp close_superseded_model_session(session, adapter, prior_sid, _switched_sid) do
    unless session_worker?(session),
      do: close_superseded_shared_session(session, adapter, prior_sid)
  end

  defp close_superseded_shared_session(session, adapter, prior_sid) do
    case Adapter.close_session(adapter, prior_sid, diagnostic: true) do
      :ok ->
        nil

      {:error, reason} ->
        Logger.warning(
          "model switch committed for #{session.session_key}, but superseded session #{prior_sid} " <>
            "could not close: #{inspect(ErrorDiagnostic.classified(reason))}"
        )

        ErrorDiagnostic.new("cleanup",
          operation: "session/close",
          session_id: prior_sid,
          status: "unverified",
          cause: ErrorDiagnostic.with_facts(reason, [])
        )
    end
  end

  defp reject_tuned_session(_config, _session, adapter, sid, sid) do
    :ok = Adapter.forget_model_residency(adapter, sid)
    nil
  end

  defp reject_tuned_session(config, session, adapter, _prior_sid, switched_sid) do
    if session_worker?(session),
      do: reject_tuned_worker(config, session, switched_sid),
      else: reject_tuned_shared_session(adapter, switched_sid)
  end

  defp session_worker?(%{harness: harness}) when is_binary(harness),
    do: Harness.session_adapter_scope?(harness)

  defp session_worker?(_session), do: false

  defp reject_tuned_worker(config, session, switched_sid) do
    coordinator = Map.get(config, :adapter_coordinator, AdapterCoordinator)

    case AdapterCoordinator.close_adapter(
           coordinator,
           adapter_key(session)
         ) do
      :ok ->
        %{status: "verified"}

      {:error, reason} ->
        %{
          status: "unverified",
          diagnostic:
            ErrorDiagnostic.new("cleanup",
              operation: "process_group_close",
              session_id: switched_sid,
              status: "unverified",
              cause: ErrorDiagnostic.with_facts(reason, [])
            )
        }
    end
  end

  defp reject_tuned_shared_session(adapter, switched_sid) do
    case Adapter.close_session(adapter, switched_sid, diagnostic: true) do
      :ok ->
        %{status: "verified"}

      {:error, reason} ->
        Logger.warning(
          "model switch database projection failed, and replacement session #{switched_sid} " <>
            "could not close: #{inspect(ErrorDiagnostic.classified(reason))}"
        )

        %{
          status: "unverified",
          diagnostic:
            ErrorDiagnostic.new("cleanup",
              operation: "session/close",
              session_id: switched_sid,
              status: "unverified",
              cause: ErrorDiagnostic.with_facts(reason, [])
            )
        }
    end
  end

  # A commit failure keeps its classification; the database error and the
  # replacement runtime's cleanup travel as its diagnostic.
  defp commit_failed(error, cleanup, sid) do
    ErrorDiagnostic.diagnosed(
      {:session_config_commit_failed, error},
      ErrorDiagnostic.with_facts(error,
        phase: "commit",
        cleanup: if(cleanup, do: {:node, cleanup_node(cleanup, sid)})
      )
    )
  end

  # The selected harness owns model and effort acceptance. Its provider is
  # known from the harness module; discovery data never gates a named request.

  # Keep the existing result shape for placement callers without consulting
  # the catalog. Missing model remains a syntax error at this boundary.

  # Registry routes: the catalog entry's credential provider must belong to the
  # selected adapter.
  defp retained_route_provider(%{model: %Model{} = current, provider: provider}, %Model{} = model) do
    if ModelCatalog.names_same_model?(current, model), do: provider
  end

  defp retained_route_provider(_session, _model), do: nil

  defp validate_catalog_model(config, host, harness, model, configured_default?, retained \\ nil)

  defp validate_catalog_model(
         config,
         host,
         harness,
         %Model{} = model,
         _configured_default?,
         retained
       ) do
    Route.resolve(harness, host, model, route_target(config, host), retained)
  end

  defp validate_catalog_model(_config, host, harness, model, configured_default?, _retained) do
    warn_dead_default(host, harness, model, configured_default?)
    {:error, %{code: "model_unavailable", message: "model must be specified"}}
  end

  defp route_target(config, host), do: fn -> Placement.account_target(config, host) end

  defp model_change_route(config, session, new_ref) do
    validate_catalog_model(
      config,
      session.host,
      session.harness,
      new_ref,
      false,
      retained_route_provider(session, new_ref)
    )
  end

  # Credential, catalog and spinup checks for a new route on `host`.
  # `run_as` names what picks the session's account besides the serving one: the
  # `:account` a spawn pins, or the `:session` whose pin applies.
  defp ready_route(config, db, host, harness, harness_atom, model, configured_default?, run_as) do
    with {:ok, routed} <-
           validate_catalog_model(config, host, harness, model, configured_default?),
         routed = route_on_account(config, db, routed, host, run_as),
         :ok <- validate_credential(config, routed, host),
         :ok <-
           Spinup.ensure_ready(config, harness_atom, host, spinup_opts(config, db, routed)),
         do: {:ok, routed}
  end

  # The in-lane re-check of a harness switch, after the lane is quiet.
  defp recheck_route_ready(config, db, host, harness, harness_atom, model, routed) do
    with {:ok, current_route} <-
           Route.validate(harness, host, model, routed.provider, route_target(config, host)),
         do:
           Spinup.ensure_ready(
             config,
             harness_atom,
             host,
             spinup_opts(config, db, Map.merge(current_route, Map.take(routed, [:account_slot])))
           )
  end

  defp move_session_workdir(config, %{harness: "antigravity"} = session, host)
       when session.host != host do
    with {:ok, destination} <- Placement.account_target(config, host) do
      verify_copy = fn _source_path, destination_path ->
        Tightbeam.Harness.Antigravity.discard_moved_identity_hook(destination, destination_path)
      end

      Placement.move_workdir(config, session.session_key, session.host, host, verify_copy)
    else
      {:error, :unknown_host} -> {:error, "Antigravity workspace placement is unavailable."}
    end
  end

  defp move_session_workdir(config, session, host),
    do: Placement.move_workdir(config, session.session_key, session.host, host)

  defp host_move_ready(config, db, %{harness: "antigravity"} = session, host) do
    if Tightbeam.Harness.Antigravity.configured?(),
      do: validate_host_move(config, db, session, host),
      else: check_credential(config, :antigravity, host)
  end

  defp host_move_ready(config, db, session, host),
    do: validate_host_move(config, db, session, host)

  # A host move checks the destination before the workdir moves.
  defp validate_host_move(config, db, session, host) do
    with {:ok, route} <-
           Route.validate(
             session.harness,
             host,
             session.model,
             session.provider,
             route_target(config, host)
           ),
         do:
           Spinup.ensure_ready(
             config,
             route.harness_id,
             host,
             spinup_opts(config, db, route)
           )
  end

  defp routing_error(%Unroutable{} = unroutable) do
    %{code: Unroutable.code(unroutable), message: Unroutable.message(unroutable)}
  end

  defp validate_credential(_config, %{account_slot: "acct_" <> _}, _machine), do: :ok

  defp validate_credential(config, %{credential_provider: provider} = routed, machine) do
    if borrows_added_account?(config, routed, machine),
      do: :ok,
      else: check_credential(config, provider, machine)
  end

  # A harness that borrows its sign-ins can be using an added account's key.
  defp borrows_added_account?(config, %{harness: harness, credential_provider: provider}, machine) do
    config = Map.put_new(config, :db, gateway_db(config))

    provider != :local_openai and Harness.borrows_sign_ins?(Harness.parse!(harness)) and
      match?("acct_" <> _, Tightbeam.Credentials.borrowed_slot(config, machine, provider))
  end

  defp borrows_added_account?(_config, _routed, _machine), do: false

  defp spawn_credential_incident(config, db, host, harness, run_as) do
    case TerminalCredentialFailure.get_open(db, host, harness) do
      nil ->
        nil

      incident ->
        case route_on_account(config, db, %{harness: harness}, host, run_as) do
          %{account_slot: "acct_" <> _} -> nil
          _ -> incident
        end
    end
  end

  # The login the session's turns will run on: the signed-in account it is
  # pinned to or that serves the harness, else the shared login. `run_as` is the
  # `:account` a spawn pins, or the `:session` whose pin applies.
  defp route_on_account(%{provider_accounts_enabled: true}, db, routed, host, run_as) do
    account =
      case run_as[:account] do
        id when is_binary(id) ->
          case Tightbeam.ProviderAccounts.get(db, id) do
            %{"slot" => slot, "loginState" => "signed_in", "enabled" => true} ->
              %{account_slot: slot}

            _ ->
              %{}
          end

        nil ->
          Tightbeam.SessionAccountPins.route(db, run_as[:session], routed.harness, host)
      end

    Map.put(routed, :account_slot, Map.get(account, :account_slot, "shared"))
  end

  defp route_on_account(_config, _db, routed, _host, _run_as), do: routed

  defp check_credential(config, :antigravity, machine) do
    with {:ok, target} <- Placement.account_target(config, machine) do
      Tightbeam.Harness.Antigravity.native_ready(target)
    else
      {:error, :unknown_host} ->
        {:error, Placement.unknown_host_denial(machine, "antigravity")}
    end
  end

  defp check_credential(config, provider, machine) do
    status = credential_status(config, provider, machine)

    case status do
      :onboarded ->
        :ok

      {:needs_onboarding, reason} ->
        # The sentence names the remedy; the diagnostic keeps the reason that
        # chose it, e.g. which check found the plan unsupported.
        {:error,
         %{
           code: "needs_onboarding",
           message: credential_remedy(reason, provider, machine)
         }
         |> ErrorDiagnostic.put(
           ErrorDiagnostic.from_reason(reason, operation: "credential_status", provider: provider)
         )}

      {:unavailable, %{reason: reason}} ->
        {:error,
         %{
           code: "credential_status_unavailable",
           message: credential_status_unavailable_message(provider, machine, reason)
         }
         |> ErrorDiagnostic.put(
           ErrorDiagnostic.from_reason(reason, operation: "credential_status", provider: provider)
         )}

      {:pending, nil} ->
        {:error,
         %{
           code: "credential_status_pending",
           message:
             "Credential status has not answered yet for #{provider} on #{machine}; retry later"
         }}
    end
  end

  defp credential_status_unavailable_message(provider, host, reason) do
    detail =
      case reason do
        :timeout -> "the host check timed out"
        {:transport, _code} -> "the host transport failed"
        :ssh_unavailable -> "SSH is unavailable"
        :lifecycle_changed -> "the credential lifecycle changed during the check"
        :lease_cleanup_failed -> "an expired onboarding lease could not be cleaned up"
        _ -> "the host check failed"
      end

    "Credential status unavailable for #{provider} on #{host}: #{detail}; " <>
      "credentials were not changed by this check. Retry shortly."
  end

  # The selected catalog row owns credential preflight. Without a row, the
  # harness's default provider names the credential that can make it bootable.

  # Single source of truth: a credential-failure `reason` -> the actionable remedy
  # sentence. Every credential-refusal seam (spawn `validate_credential`, the turn
  # `unonboarded_refusal`, and `error_sentence` flattening) names through this one
  # function, so the r4.2 discipline lives in exactly one place: onboarding is named
  # ONLY for reasons onboarding can actually fix (missing/expired/revoked). A transient
  # server outage says retry (NOT onboard), an unsupported plan says onboarding won't help.
  # This replaces the two divergent seams the incident exposed: the spawn seam OVER-named
  # (every reason -> "run onboard") and the turn seam UNDER-named (only `:missing`), so an
  # expired/transient turn got a raw error or a misdirect instead of an actionable remedy.
  #
  # `:in_progress` has NO bespoke remedy here (it flattens via the catch-all). The PO's
  # refinement — NAME the live ceremony (origin session + started-at), consistent with
  # outcome 2 — needs the lease's `origin_session`/`started_at`, which do NOT exist at this
  # base (the lease is `%{id, path, expires_at}`); those fields are outcome 2's deliverable.
  # So the bespoke `:in_progress` remedy is DEFERRED to outcome 2, which owns that data; the
  # interim flatten still removes the old false "run onboard" (the r4.2 fix). This mirrors the
  # :prompt-401 deferral to Card 2 — defer the precise naming to the card that owns the signal.
  defp credential_remedy(reason, provider, host) do
    onboard = "Run on #{host}: " <> Tightbeam.Credentials.onboard_command(provider)

    case reason do
      :missing ->
        "Tightbeam has no credential for #{provider} on #{host}. It does not use or " <>
          "import your normal CLI login; Tightbeam keeps its own. #{onboard}"

      :expired ->
        "Tightbeam's credential for #{provider} on #{host} has expired. #{onboard}"

      :revoked ->
        "Tightbeam's credential for #{provider} on #{host} is no longer valid " <>
          "(revoked, or rejected in flight). #{onboard}"

      :credential_server_unavailable ->
        "Tightbeam could not reach the credential server for #{provider} on #{host}. " <>
          "This is transient — retry shortly. Do not re-onboard; the credential may be fine."

      :unsupported ->
        unsupported_credential_message(provider, host)

      {:unsupported, _detail} ->
        unsupported_credential_message(provider, host)

      other ->
        "Tightbeam cannot use the credential for #{provider} on #{host}: " <>
          "#{credential_reason_phrase(other)}."
    end
  end

  defp unsupported_credential_message(provider, host) do
    "The #{provider} account on #{host} is not usable here (no supported subscription). " <>
      "Onboarding will not help; the account needs a supported plan."
  end

  # A bounded, human phrase for an unexpected reason — never a raw `inspect` of a large
  # ACP error map in an operator's chat (G3). Atoms and short tuples read plainly.
  defp credential_reason_phrase(reason) when is_atom(reason), do: to_string(reason)

  defp credential_reason_phrase(reason), do: bounded_inspect(reason, 200)

  # A cut is marked with the length it came from, so a reader can tell the
  # phrase is partial instead of taking the prefix for the whole reason.
  # Redact before cutting: a length bound is not a redaction, and cutting first
  # could leave a secret's prefix that no longer matches a redaction pattern.
  defp bounded_inspect(reason, limit) do
    text = reason |> inspect() |> ErrorDiagnostic.redact_text()
    length = String.length(text)

    if length > limit,
      do: String.slice(text, 0, limit) <> "… [truncated from #{length} characters]",
      else: text
  end

  # A credential failure at the turn seam, named through the one shared remedy function.
  # Read the credential health for {host, harness}; when it AFFIRMATIVELY reports a
  # needs-onboarding reason (missing/expired/revoked/unsupported/in_progress), name the
  # per-reason remedy — at every stage, including :prompt. We do NOT name
  # `:credential_server_unavailable`: it means "could not ASK" (a transient), and at a turn
  # failure the real fault is usually the adapter/host; overriding it with a bogus credential
  # sentence is the could-not-ask misroute this codebase keeps punishing (29 adapter-heal
  # arenas run without a Credentials server). The transient IS named at the spawn seam, where
  # the check is deliberate — that seam policy difference is intentional; the wording is shared.
  #
  # HELD (pending the PO's a-vs-b scope ruling): a credential that expires and 401s IN FLIGHT
  # fails at :prompt with catalog health still `:fresh` — real expiry is storage-blind, so no
  # health signal names it; only the :prompt ACP auth-error SHAPE does. That own-detection
  # (Card-1 fragile string-match vs Card-2 401-observed health) is deferred; it lands on top of
  # this seam without changing it (preserved on branch o6-prompt401-naming-built). Until then,
  # G3 flatten (error_sentence) still ensures such a turn renders human prose, never a raw
  # inspected map.
  defp turn_credential_refusal(session) do
    health =
      try do
        {_entries, health} =
          Tightbeam.ModelCatalog.get(session.host, session.harness, Tightbeam.ModelCatalog)

        health
      catch
        # No catalog server is a boot shape, not evidence of anything.
        :exit, {:noproc, _} ->
          :unavailable_server

        :exit, reason ->
          Logger.warning(
            "turn credential check could not read the model catalog (#{ErrorDiagnostic.log_summary(:exit, reason)})"
          )

          :unavailable_server
      end

    case health do
      {:unavailable, {:needs_onboarding, reason}} ->
        if affirmative_credential_reason?(reason) do
          provider = session_credential_provider(session)
          {:refused, credential_remedy(reason, provider, session.host)}
        else
          :not_applicable
        end

      _ ->
        :not_applicable
    end
  end

  # Reasons that affirmatively say "act on the credential" (vs `:credential_server_unavailable`,
  # a couldn't-ask transient that must not override an adapter/host fault).
  defp affirmative_credential_reason?(:missing), do: true
  defp affirmative_credential_reason?(:expired), do: true
  defp affirmative_credential_reason?(:revoked), do: true
  defp affirmative_credential_reason?(:unsupported), do: true
  defp affirmative_credential_reason?({:unsupported, _}), do: true
  defp affirmative_credential_reason?(_), do: false

  # Extract an error map's human-readable text (message + details) for G3 flattening — never a
  # raw `inspect` of a large ACP error map in an operator's chat.
  defp error_map_text(reason) when is_binary(reason), do: reason

  defp error_map_text(reason) when is_map(reason) do
    message = map_get_any(reason, ["message", :message]) || ""
    data = map_get_any(reason, ["data", :data]) || %{}

    details =
      if is_map(data) do
        [map_get_any(data, ["message", :message]), map_get_any(data, ["details", :details])]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> Enum.join(" ")
      else
        to_string(data)
      end

    String.trim("#{message} #{details}")
  end

  defp error_map_text(reason), do: inspect(reason)

  defp map_get_any(map, keys) do
    Enum.find_value(keys, fn key ->
      case Map.fetch(map, key) do
        {:ok, value} -> value
        :error -> nil
      end
    end)
  end

  defp credential_status(%{credential_status: status}, provider, _machine)
       when is_function(status, 1),
       do: status.(provider)

  defp credential_status(%{credential_status: status}, provider, machine)
       when is_function(status, 2),
       do: status.(provider, machine)

  defp credential_status(_config, provider, machine) do
    server = Tightbeam.Credentials.server(machine)

    case GenServer.whereis(server) do
      nil -> {:needs_onboarding, :credential_server_unavailable}
      _pid -> Tightbeam.Credentials.admission_status(provider, server)
    end
  end

  defp stop_provider_runtime(provider, machine) do
    provider
    |> Harness.harnesses_for_provider_runtime()
    |> Enum.reduce(:ok, fn module, result ->
      close_result =
        AdapterCoordinator.close_adapter(
          Tightbeam.AdapterCoordinator,
          {module.id(), "shared", machine},
          :credential_replacement
        )

      case {result, close_result} do
        {:ok, :ok} -> :ok
        {:ok, {:error, _reason} = error} -> error
        {{:error, _reason} = error, _later_result} -> error
      end
    end)
  end

  defp capture_credential_sessions(db, provider, machine) do
    harnesses =
      provider |> Harness.harnesses_for_provider_runtime() |> MapSet.new(& &1.wire_name())

    %{
      provider: provider,
      machine: machine,
      sessions:
        db
        |> Org.list_for_user("", true)
        |> Enum.filter(fn session ->
          MapSet.member?(harnesses, session.harness) and
            session.host == machine and
            session.provider == Atom.to_string(provider)
        end)
    }
  end

  defp publish_credential_sessions(
         db,
         %{provider: provider, machine: machine, sessions: sessions},
         transition
       ) do
    Enum.each(sessions, fn session ->
      best_effort(fn ->
        {:ok, _outcome} =
          DB.transaction(db, fn txn ->
            outcome =
              Projection.append_in_txn(txn, %{
                session_key: session.session_key,
                role: "user",
                content: credential_transition_message(provider, machine, transition),
                sender: "process:tightbeam"
              })

            case outcome do
              {:appended, message} ->
                Tightbeam.Firehose.Publisher.message_in_txn(
                  txn,
                  session.session_key,
                  message,
                  session.owner_user_id
                )

              _ ->
                :ok
            end

            outcome
          end)
      end)
    end)
  end

  defp credential_transition_message(provider, machine, :terminal) do
    "#{provider} credential on #{machine} is terminal; this session is parked pending re-onboarding."
  end

  defp credential_transition_message(provider, machine, :onboarded) do
    "#{provider} credential on #{machine} was re-onboarded; this session may resume."
  end

  defp start_provider_runtime(provider, kind, machine) do
    # A harness that borrows the sign-in starts with its next turn, so whether it
    # can run here never decides whether the sign-in worked.
    owners =
      provider
      |> Harness.harnesses_for_provider_runtime()
      |> Enum.reject(&Harness.borrows_sign_ins?/1)

    {started, failed} =
      Enum.reduce(owners, {[], []}, fn module, {started, failed} ->
        key = {module.id(), "shared", machine}

        case AdapterCoordinator.adapter_for(
               Tightbeam.AdapterCoordinator,
               key,
               credential_kind: kind
             ) do
          {:ok, _pid, _generation} ->
            {[module.wire_name() | started], failed}

          {:error, reason} ->
            {started, [%{harness: module.wire_name(), reason: reason} | failed]}
        end
      end)

    case Enum.reverse(failed) do
      [] ->
        :ok

      failed ->
        {:error,
         {:provider_runtime_start_failed, %{started: Enum.reverse(started), failed: failed}}}
    end
  end

  # "The selection came ENTIRELY from configured policy" — which is the only
  # case where blaming the configured default is true. Keyed on `p[:model]`
  # alone, an effort-only selection with a bad effort was reported as a broken
  # default: a refusal naming the wrong cause, and the operator sent to change
  # a setting that was never the problem.
  defp from_default?(params), do: Model.named_fields(params) == %{}

  defp warn_dead_default(_host, _harness, _model, false), do: :ok

  defp warn_dead_default(host, harness, model, true) do
    Logger.warning(
      "configured default model #{inspect(Model.describe(model))} is not currently offered by " <>
        "#{harness} on host #{host}"
    )
  end

  defp remove_override_result(config, db, call) do
    p = call.params

    with %{} = session <- Org.get(db, call.session_key),
         :ok <- session_mutation_allowed(db, call.origin, session),
         {:ok, overrides, removed} <- remove_override_value(session.overrides, p) do
      base = Archetypes.get(session.archetype) || Archetypes.builtin_default()
      harness = Harness.parse!(session.harness).id()

      identity_name =
        Placement.identity_name(
          config,
          base,
          overrides,
          harness,
          session.identity_name
        )

      carry_pinned_overrides(config.base_dir, session.identity_name, identity_name, overrides)
      updated = Org.set_identity(db, session.session_key, overrides, identity_name)

      if identity_name != session.identity_name and
           not Org.identity_name_exists?(db, session.identity_name) do
        File.rm_rf!(Path.join([config.base_dir, "identity", "pinned", session.identity_name]))
      end

      append_session_restart_marker(
        db,
        updated.session_key,
        session.identity_name,
        updated.identity_name
      )

      prompt = "Your override \"#{removed}\" was removed by the operator; disregard it."
      notify_session(config, db, session.session_key, prompt)

      %{ok: true, identity_name: identity_name, overrides: overrides}
    else
      nil -> %{ok: false, code: "not_found"}
      {:error, error} -> error
    end
  end

  defp remove_override_value(nil, _params) do
    {:error, %{code: "invalid_overrides", message: "session has no overrides"}}
  end

  defp remove_override_value(overrides, %{skill: skill}) when is_binary(skill) do
    skills = Map.get(overrides, "skills_add", [])

    if skill in skills do
      updated = put_or_drop(overrides, "skills_add", List.delete(skills, skill))
      {:ok, empty_override_to_nil(updated), skill}
    else
      {:error,
       %{code: "invalid_overrides", message: "session override does not elect skill #{skill}"}}
    end
  end

  defp remove_override_value(overrides, %{guidance: true}) do
    if Map.has_key?(overrides, "guidance_extra") do
      {:ok, overrides |> Map.delete("guidance_extra") |> empty_override_to_nil(), "guidance"}
    else
      {:error, %{code: "invalid_overrides", message: "session override has no guidance_extra"}}
    end
  end

  defp remove_override_value(_overrides, _params) do
    {:error,
     %{
       code: "invalid_overrides",
       message: "remove_override requires skill: <name> or guidance: true"
     }}
  end

  defp put_or_drop(map, key, []), do: Map.delete(map, key)
  defp put_or_drop(map, key, value), do: Map.put(map, key, value)
  defp empty_override_to_nil(map) when map_size(map) == 0, do: nil
  defp empty_override_to_nil(map), do: map

  defp spinup_opts(config, db, route) do
    [
      db: db,
      credential_provider: route.credential_provider,
      credential_names: route.credential_names,
      account_slot: Map.get(route, :account_slot, "shared")
    ]
    |> maybe_put_opt(:sh, config[:sh])
    |> maybe_put_opt(:patch_adapter, config[:patch_adapter])
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  # The agent ELECTS its reply's attention tier, during its own turn. An agent
  # elects between normal (0, what electing nothing gets) and high (1); `low`
  # (-1) exists in the same vocabulary but is the substrate's own election over
  # its ambient notices, not something a reply asks for. The substrate derives
  # nothing here — there is no kind-to-tier mapping and no anti-inflation rule —
  # and what a client DOES with the tier is the client's business.
  #
  # The target turn is never named by the caller: it is the caller session's
  # running turn, which the lane serializes to exactly one.
  defp attend_result(db, call) do
    case call[:principal] do
      {:session, session_key} ->
        tier = if call.params[:high] == true, do: 1, else: 0

        {:ok, result} =
          DB.transaction(db, fn txn ->
            case running_turn_seq_in_txn(txn, session_key) do
              nil ->
                %{code: "no_running_turn", message: "attend elects during your own turn"}

              seq ->
                DB.Txn.q(txn, "UPDATE turns SET replyAttention = ?2 WHERE seq = ?1", [seq, tier])
                %{turn_seq: seq, attention: Projection.attention_name(tier)}
            end
          end)

        result

      _ ->
        %{code: "invalid", message: "attend requires a session caller"}
    end
  end

  defp running_turn_seq_in_txn(txn, session_key) do
    case DB.Txn.q(
           txn,
           "SELECT seq FROM turns WHERE sessionKey = ?1 AND status = 'running' " <>
             "AND status IN ('queued','running') LIMIT 1",
           [session_key]
         ) do
      [[seq]] -> seq
      [] -> nil
    end
  end

  defp elected_attention(db, turn_seq) do
    {:ok, [[tier]]} = DB.query(db, "SELECT replyAttention FROM turns WHERE seq = ?1", [turn_seq])

    tier
  end

  defp retire_result(config, db, call) do
    p = call.params

    owner =
      case call.principal do
        {:process, _} ->
          case Org.get(db, call.session_key) do
            %{owner_user_id: owner} -> owner
            _ -> nil
          end

        _ ->
          principal_caller(db, call)[:owner_user_id]
      end

    prior = if p[:idempotency_key], do: Idempotency.get(db, owner, "retire", p.idempotency_key)

    cond do
      p[:dry_run] == true ->
        retire_preview(config, db, owner, call)

      prior && prior.session_key == call.session_key && p[:acknowledge_loss] != true ->
        retired_keys = retired_subtree_keys(db, call.session_key)

        kept_descendants =
          retirement_move_replay(db, call.session_key, owner, p[:idempotency_key])

        %{
          deleted_session_key: call.session_key,
          retired_session_keys: retired_keys,
          retired_sessions: Enum.map(retired_keys, &retired_workspace_entry(config, db, &1)),
          deferred: []
        }
        |> maybe_put_kept_descendants(kept_descendants)
        |> then(&retire_replay_observation(db, call, &1))

      true ->
        case Org.get(db, call.session_key) do
          # A Main is every role's fallback and every user reference's
          # resolution target: retiring one would open the void invariant 1
          # forbids. Mains are permanent by construction, not by vigilance.
          %{owner_user_id: ^owner, is_built_in: true} ->
            %{
              code: "denied",
              message:
                "main sessions are permanent — they are the fallback for roles and user references"
            }

          %{owner_user_id: ^owner} = session ->
            if session.state == "active" and p[:acknowledge_loss] != true do
              principal = retirement_principal_ref(call.principal)
              retirement_request_id = "rtr_" <> Tightbeam.Id.uuid4()

              {:ok, result} =
                DB.transaction_then(
                  db,
                  fn txn ->
                    case retirement_plan_in_txn(
                           txn,
                           session.session_key,
                           owner,
                           p[:keep_open_descendants] == true
                         ) do
                      %{code: "open_descendants"} = refusal ->
                        unfinished =
                          Tightbeam.Retirements.stopped_in_txn(
                            txn,
                            session.session_key,
                            call.principal,
                            p[:keep_open_descendants] == true,
                            refusal.accountable_parent,
                            refusal
                          )

                        Map.put(refusal, :unfinished_retirement, unfinished)

                      %{code: _} = refusal ->
                        refusal

                      %{target_active?: false} ->
                        %{retired: [], deferred: [], kept_descendants: []}

                      plan ->
                        Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)

                        result =
                          retire_cascade_in_txn(
                            txn,
                            plan,
                            owner,
                            principal,
                            "retired: session retired before execution",
                            retirement_request_id,
                            p[:idempotency_key],
                            call
                          )

                        if result.retired != [] and p[:idempotency_key] do
                          Idempotency.put_in_txn(txn, %{
                            owner_user_id: owner,
                            operation: "retire",
                            idempotency_key: p.idempotency_key,
                            session_key: session.session_key
                          })
                        end

                        result
                    end
                  end,
                  fn txn, result ->
                    unless result[:code], do: Tightbeam.Wakes.row_commit_in_txn(txn, [])
                    result
                  end,
                  # No refusal records a row transition, so the data kind,
                  # which runs every recorded transition, does the same work.
                  data_kind: "row-commit-effects"
                )

              if result[:code] do
                result
              else
                Enum.each(result.retired, fn retired ->
                  try do
                    Map.get(config, :on_retired, fn _ -> :ok end).(retired.session_key)

                    Enum.each(retired.assignments, fn assignment ->
                      emit_assignment_change(db, assignment.assignment_id, assignment.from_state)
                    end)
                  rescue
                    error ->
                      best_effort_failed("retire_notifications", :error, error, __STACKTRACE__)
                  catch
                    kind, reason ->
                      best_effort_failed("retire_notifications", kind, reason, __STACKTRACE__)
                  end
                end)

                reap_retired_sessions(config, db, Enum.map(result.retired, & &1.session_key))

                %{
                  deleted_session_key: session.session_key,
                  retired_session_keys: Enum.map(result.retired, & &1.session_key),
                  retired_sessions:
                    Enum.map(result.retired, &retired_workspace_entry(config, db, &1.session_key)),
                  deferred: result.deferred
                }
                |> maybe_put_kept_descendants(result.kept_descendants)
                |> maybe_put_retired_rules(result[:saved_rules])
                |> then(fn response ->
                  if result[:unfinished_retirement],
                    do: Map.put(response, :unfinished_retirement, result.unfinished_retirement),
                    else: response
                end)
              end
            else
              retired_workspace_response(config, db, call, session, p[:acknowledge_loss] == true)
            end

          _ ->
            %{code: "not_found"}
        end
    end
  end

  # Retiring an already-retired session reports the work its workspace
  # cleanup is holding back, and `acknowledge_loss` lets that cleanup delete it.
  defp retired_workspace_response(config, db, call, session, acknowledge?) do
    keys = [session.session_key | retired_subtree_keys(db, session.session_key)] |> Enum.uniq()

    held =
      Enum.flat_map(keys, fn key ->
        db
        |> WorkspaceCleanup.held_losses(key)
        |> Enum.map(
          &Map.merge(&1, %{"session_key" => key, "display_name" => retired_display_name(db, key)})
        )
      end)

    cond do
      acknowledge? and held == [] ->
        %{code: "invalid", message: "no held workspace losses to acknowledge"}

      acknowledge? ->
        by = retirement_principal_ref(call.principal)
        Enum.each(keys, &WorkspaceCleanup.acknowledge(db, &1, by))
        workspace_response(config, db, call, session, keys, %{acknowledged_losses: held})

      held != [] ->
        workspace_response(config, db, call, session, keys, %{held_losses: held})

      true ->
        workspace_response(config, db, call, session, keys, %{})
    end
  end

  # Retire returns before any workspace is touched: cleanup is queued and runs
  # one session at a time. Each entry says where the workdir is and how its
  # cleanup stands (queued, held, blocked, completed).
  defp retired_workspace_entry(config, db, key) do
    session = Org.get(db, key)

    workdir =
      try do
        Tightbeam.Placement.workdir_path(config, session)
      rescue
        exception ->
          Logger.warning(
            "retired workspace lookup failed (#{ErrorDiagnostic.log_summary(:error, exception)})"
          )

          nil
      end

    status = WorkspaceCleanup.status(db, key) || %{cleanup: "queued", reasons: []}

    archive_path =
      if status.cleanup == "completed",
        do: status[:archive_path],
        else: status[:archive_path] || WorkspaceCleanup.projected_archive(config, db, session)

    Map.merge(status, %{
      session_key: key,
      display_name: session && session.display_name,
      host: session && session.host,
      workdir: workdir,
      archive_host: session && session.host,
      archive_path: archive_path
    })
  end

  defp retired_display_name(db, key) do
    case Org.get(db, key) do
      %{display_name: name} -> name
      _ -> nil
    end
  end

  # Read-only. Shows the blast radius of a retire: every session it would
  # remove (with what its workspace scan finds on its own host), every
  # session it would keep, and whether it would refuse without
  # --keep-open-descendants. Nothing is written.
  defp retire_preview(config, db, owner, call) do
    case Org.get(db, call.session_key) do
      %{owner_user_id: ^owner, is_built_in: true} ->
        %{
          code: "denied",
          message:
            "main sessions are permanent — they are the fallback for roles and user references"
        }

      %{owner_user_id: ^owner, state: "active"} ->
        {:ok, {plan, saved_rules}} =
          DB.transaction(db, fn txn ->
            plan = retirement_plan_in_txn(txn, call.session_key, owner, true)
            keys = Enum.map(plan.retired, & &1.session_key)
            {plan, Tightbeam.SavedRules.anchored_to(txn, keys)}
          end)

        scans =
          WorkspaceCleanup.preview(config, db, Enum.map(plan.retired, & &1.session_key))

        %{
          dry_run: true,
          session_key: call.session_key,
          would_retire: scans,
          would_keep: Enum.map(plan.kept, &session_details/1),
          would_keep_protected_roots: Enum.map(plan.frontiers, &protected_descendant_details/1),
          requires_keep_open_descendants: plan.frontiers != [],
          sessions_with_held_work: Enum.count(scans, &(&1.losses != []))
        }
        |> maybe_put_retired_rules(saved_rules)

      %{owner_user_id: ^owner} = session ->
        retired_workspace_response(config, db, call, session, false)

      _ ->
        %{code: "not_found"}
    end
  end

  defp workspace_response(config, db, call, session, keys, extra) do
    retire_replay_observation(
      db,
      call,
      Map.merge(
        %{
          deleted_session_key: session.session_key,
          retired_session_keys: [],
          retired_sessions: Enum.map(keys, &retired_workspace_entry(config, db, &1)),
          deferred: []
        },
        extra
      )
    )
  end

  defp retire_withdraw_result(db, call) do
    owner =
      case call.principal do
        {:process, _} ->
          case Org.get(db, call.session_key) do
            %{owner_user_id: owner} -> owner
            _ -> nil
          end

        _ ->
          principal_caller(db, call)[:owner_user_id]
      end

    case Org.get(db, call.session_key) do
      %{owner_user_id: ^owner} ->
        {:ok, result} =
          DB.transaction(db, fn txn ->
            Tightbeam.Retirements.withdraw_in_txn(
              txn,
              call.session_key,
              call.principal,
              call.params[:reason]
            )
          end)

        result

      _ ->
        %{code: "not_found"}
    end
  end

  defp retire_replay_observation(db, call, result) do
    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)
      end)

    result
  end

  defp critical_result(config, db, call) do
    with {:session, session_key} <- call[:principal],
         %{state: "active"} <- Org.get(db, session_key),
         duration when is_integer(duration) and duration > 0 <- call.params[:for_ms],
         reason when is_binary(reason) and reason != "" <- call.params[:reason] do
      hard_cap = Map.get(config, :critical_lease_hard_cap_ms, 14_400_000)
      lease = CriticalLeases.declare(db, session_key, duration, reason, hard_cap, call)

      %{
        session_key: session_key,
        reason: lease.reason,
        expires_at: lease.expires_at,
        hard_deadline: lease.hard_deadline
      }
    else
      nil -> %{code: "not_found"}
      _ -> %{code: "invalid", message: "critical requires a session caller, --for, and --reason"}
    end
  end

  defp retirement_plan_in_txn(txn, root_key, owner, keep_open_descendants?) do
    rows =
      Tightbeam.SessionStore.named_lineage_in_txn(txn)

    sessions_by_key =
      Map.new(rows, fn [key, parent_key, state, display_name] ->
        {key,
         %{
           session_key: key,
           parent_session_key: parent_key,
           state: state,
           display_name: display_name
         }}
      end)

    children = Enum.group_by(rows, &Enum.at(&1, 1))

    case Map.get(sessions_by_key, root_key) do
      nil ->
        %{code: "not_found"}

      %{state: "retired"} ->
        %{target_active?: false}

      %{state: "active"} = root ->
        subtree = session_subtree(sessions_by_key, children, root_key)
        active_subtree = Enum.filter(subtree, &(&1.state == "active"))
        descendants = Enum.reject(active_subtree, &(&1.session_key == root_key))
        protected = Enum.flat_map(descendants, &protected_descendant_in_txn(txn, &1))
        protected_keys = MapSet.new(Enum.map(protected, & &1.session_key))

        frontiers =
          Enum.reject(protected, fn session ->
            has_protected_ancestor?(
              session.parent_session_key,
              root_key,
              protected_keys,
              sessions_by_key
            )
          end)

        accountable_parent =
          if protected == [], do: nil, else: accountable_parent(root, sessions_by_key, owner)

        kept_keys =
          frontiers
          |> Enum.reduce(MapSet.new(), fn frontier, keys ->
            children
            |> subtree_keys(frontier.session_key)
            |> Enum.reduce(keys, &MapSet.put(&2, &1))
          end)

        retired = Enum.reject(active_subtree, &MapSet.member?(kept_keys, &1.session_key))
        kept = Enum.filter(active_subtree, &MapSet.member?(kept_keys, &1.session_key))

        if protected != [] and not keep_open_descendants? do
          %{
            code: "open_descendants",
            message:
              "retire refused because active descendants hold open work or roles; no sessions or descendant work were changed",
            protected_descendants: Enum.map(protected, &protected_descendant_details/1),
            retired_sessions: Enum.map(retired, &session_details/1),
            accountable_parent: session_details(accountable_parent)
          }
        else
          %{
            target_active?: true,
            root_key: root_key,
            owner: owner,
            keep_open_descendants: keep_open_descendants?,
            retired: retired,
            kept: kept,
            frontiers: frontiers,
            accountable_parent: accountable_parent
          }
        end
    end
  end

  defp session_subtree(sessions_by_key, children, root_key) do
    walk = fn walk, key ->
      descendants =
        children
        |> Map.get(key, [])
        |> Enum.flat_map(fn [child_key | _] -> walk.(walk, child_key) end)

      case Map.get(sessions_by_key, key) do
        nil -> descendants
        session -> descendants ++ [session]
      end
    end

    walk.(walk, root_key)
  end

  defp subtree_keys(children, root_key) do
    descendants =
      children
      |> Map.get(root_key, [])
      |> Enum.flat_map(fn [child_key | _] -> subtree_keys(children, child_key) end)

    [root_key | descendants]
  end

  defp has_protected_ancestor?(nil, _root_key, _protected_keys, _sessions_by_key), do: false
  defp has_protected_ancestor?(root_key, root_key, _protected_keys, _sessions_by_key), do: false

  defp has_protected_ancestor?(key, root_key, protected_keys, sessions_by_key) do
    MapSet.member?(protected_keys, key) or
      case Map.get(sessions_by_key, key) do
        %{parent_session_key: parent_key} ->
          has_protected_ancestor?(parent_key, root_key, protected_keys, sessions_by_key)

        nil ->
          false
      end
  end

  defp protected_descendant_in_txn(txn, session) do
    assignments =
      Txn.q(
        txn,
        "SELECT id, subject FROM assignments WHERE holderKey=?1 AND state='open' ORDER BY id",
        [session.session_key]
      )
      |> Enum.map(fn [id, subject] -> %{assignment_id: id, subject: subject} end)

    roles =
      Txn.q(txn, "SELECT name FROM roles WHERE boundSessionKey=?1 ORDER BY name", [
        session.session_key
      ])
      |> Enum.map(fn [name] -> name end)

    if assignments == [] and roles == [] do
      []
    else
      [Map.merge(session, %{assignments: assignments, roles: roles})]
    end
  end

  defp accountable_parent(root, sessions_by_key, owner) do
    nearest_active_parent(root.parent_session_key, sessions_by_key, MapSet.new()) ||
      Map.fetch!(sessions_by_key, Org.personal_session_key(owner))
  end

  defp nearest_active_parent(nil, _sessions_by_key, _seen), do: nil

  defp nearest_active_parent(key, sessions_by_key, seen) do
    if MapSet.member?(seen, key) do
      nil
    else
      case Map.get(sessions_by_key, key) do
        %{state: "active"} = session ->
          session

        %{parent_session_key: parent_key} ->
          nearest_active_parent(parent_key, sessions_by_key, MapSet.put(seen, key))

        nil ->
          nil
      end
    end
  end

  defp session_details(session) do
    %{session_key: session.session_key, display_name: session.display_name}
  end

  defp protected_descendant_details(session) do
    %{
      session_key: session.session_key,
      display_name: session.display_name,
      assignments: session.assignments,
      roles: session.roles
    }
  end

  defp maybe_put_kept_descendants(result, []), do: result
  defp maybe_put_kept_descendants(result, kept), do: Map.put(result, :kept_descendants, kept)

  defp retirement_move_replay(db, root_key, owner, idempotency_key) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT m.childSessionKey,s.displayName,m.newCurrentParentSessionKey,p.displayName
        FROM session_retirement_parent_moves m
        JOIN sessions s ON s.sessionKey=m.childSessionKey
        JOIN sessions p ON p.sessionKey=m.newCurrentParentSessionKey
        WHERE m.retiredTargetSessionKey=?1 AND m.ownerUserId=?2 AND m.idempotencyKey=?3
        ORDER BY m.eventSeq
        """,
        [root_key, owner, idempotency_key]
      )

    Enum.map(rows, fn [session_key, display_name, parent_session_key, parent_display_name] ->
      %{
        session_key: session_key,
        display_name: display_name,
        parent_session_key: parent_session_key,
        parent_display_name: parent_display_name
      }
    end)
  end

  defp retired_subtree_keys(db, root_key) do
    {:ok, rows} =
      Tightbeam.SessionStore.query_lineage(db)

    children = Enum.group_by(rows, &Enum.at(&1, 1))

    walk = fn walk, key ->
      descendants =
        children
        |> Map.get(key, [])
        |> Enum.flat_map(fn [child_key, _parent, _state] -> walk.(walk, child_key) end)

      state =
        Enum.find_value(rows, fn
          [^key, _parent, row_state] -> row_state
          _ -> nil
        end)

      if state == "retired", do: descendants ++ [key], else: descendants
    end

    walk.(walk, root_key)
  end

  defp maybe_put_retired_rules(result, rules) when rules in [nil, []], do: result

  defp maybe_put_retired_rules(result, rules),
    do: Map.put(result, :saved_rules_without_anchor, rules)

  defp retire_cascade_in_txn(
         txn,
         plan,
         owner,
         principal,
         drain_reason,
         retirement_request_id,
         idempotency_key,
         call
       ) do
    # The plan was read from this transaction's tree snapshot. The walk is
    # parent-last so each member's own active descendants have already been
    # handled when its retirement effects run.
    subtree = plan.retired
    now = System.system_time(:millisecond)

    leased =
      Enum.flat_map(subtree, fn member ->
        case CriticalLeases.active_in_txn(txn, member.session_key, now) do
          nil -> []
          lease -> [lease]
        end
      end)

    if leased == [] do
      keys = Enum.map(subtree, & &1.session_key)
      saved_rules = Tightbeam.SavedRules.anchored_to(txn, keys)
      Tightbeam.Retirements.retiring_in_txn(txn, keys)

      kept_descendants =
        Enum.flat_map(plan.frontiers, fn frontier ->
          case Org.record_retirement_parent_move_in_txn(
                 txn,
                 owner,
                 frontier.session_key,
                 plan.root_key,
                 plan.accountable_parent.session_key,
                 principal,
                 retirement_request_id,
                 idempotency_key
               ) do
            :unchanged ->
              []

            move ->
              [
                %{
                  session_key: move.session_key,
                  display_name: move.display_name,
                  parent_session_key: move.new_parent_session_key,
                  parent_display_name: move.new_parent_display_name
                }
              ]
          end
        end)

      retired =
        Enum.map(subtree, fn member ->
          assignments =
            Org.retire_member_in_txn(
              txn,
              member.session_key,
              owner,
              principal,
              drain_reason
            )

          %{session_key: member.session_key, assignments: assignments}
        end)

      # Resolve receivers only after the whole retiring set is inactive. A
      # parent retiring in this transaction cannot take its child's conversation.
      Org.finish_retirement_group_in_txn(txn, Enum.map(retired, & &1.session_key))

      retired
      |> Enum.flat_map(& &1.assignments)
      |> Enum.map(& &1.work_item_id)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()
      |> Enum.each(&Tightbeam.WorkItemSummary.publish_change_in_txn(txn, &1, call))

      %{
        retired: retired,
        deferred: [],
        kept_descendants: kept_descendants,
        saved_rules: saved_rules
      }
    else
      deadline = Enum.max_by(leased, & &1.hard_deadline).hard_deadline

      unfinished =
        Tightbeam.Retirements.stopped_in_txn(
          txn,
          plan.root_key,
          call.principal,
          plan.keep_open_descendants,
          plan.accountable_parent ||
            Org.get_in_txn(
              txn,
              Tightbeam.Retirements.accountable_parent_in_txn(txn, plan.root_key)
            ),
          %{hard_deadline: deadline}
        )

      deferred =
        Enum.map(subtree, fn member ->
          direct = Enum.find(leased, &(&1.session_key == member.session_key))

          if direct do
            schedule_retire_intent_in_txn(
              txn,
              plan.root_key,
              member.session_key,
              owner,
              direct,
              unfinished.owner.session_key,
              deadline
            )
          end

          %{
            session_key: member.session_key,
            until: (direct && direct.hard_deadline) || deadline,
            reason: (direct && direct.reason) || "deferred by leased subtree"
          }
        end)

      %{retired: [], deferred: deferred, kept_descendants: [], unfinished_retirement: unfinished}
    end
  end

  defp retirement_principal_ref({:user, id}), do: "user:" <> id
  defp retirement_principal_ref({:session, key}), do: "session:" <> key
  defp retirement_principal_ref({:process, name}), do: "process:" <> name

  defp schedule_retire_intent_in_txn(
         txn,
         root_key,
         session_key,
         owner,
         lease,
         retry_owner,
         retry_deadline
       ) do
    wake_id = retire_intent_wake_id(root_key, session_key)

    case Txn.q(txn, "SELECT 1 FROM wakes WHERE wakeId=?1", [wake_id]) do
      [] ->
        wake =
          Wakes.schedule_in_txn(txn, %{
            wake_id: wake_id,
            session_key: session_key,
            origin: "user:#{owner}",
            prompt:
              Tightbeam.Reminders.render(txn, "critical-lease-retire", %{
                reason: lease.reason,
                hard_deadline: lease.hard_deadline,
                retry_owner: retry_owner,
                retry_deadline: retry_deadline
              }),
            due_at: lease.hard_deadline
          })

        Wakes.publish_change_in_txn(txn, "wake.scheduled", wake.wake_id)

      [[1]] ->
        :ok
    end
  end

  defp retire_intent_wake_id(root_key, session_key) do
    digest = :crypto.hash(:sha256, root_key <> "\0" <> session_key) |> Base.encode16(case: :lower)
    "w_retire_" <> digest
  end

  # Retire durability owns the ordering: every DB transition commits before
  # this seam touches a harness. Session workers are stopped as process trees.
  # Other conversations are closed on the engine that holds them.
  # Every operation is guarded so an absent/dead adapter cannot undo a retire.
  defp reap_retired_sessions(_config, _db, []), do: []

  defp reap_retired_sessions(config, db, session_keys) do
    coordinator = Map.get(config, :adapter_coordinator, Tightbeam.AdapterCoordinator)

    try do
      retired =
        session_keys
        |> Enum.flat_map(fn session_key ->
          case Org.get(db, session_key) do
            nil ->
              []

            session ->
              pointer = Org.current_pointer(db, session_key)
              placement_key = {Harness.parse!(session.harness).id(), "shared", session.host}

              [
                %{
                  session: session,
                  session_key: session_key,
                  sid: pointer && pointer.harness_session_id,
                  key: route_adapter_key(session, resident_route(db, session)),
                  placement_key: placement_key
                }
              ]
          end
        end)

      # A session can still have its own worker from before its conversation
      # moved to an added account.
      worker_sessions =
        for %{session: session} = entry <- retired,
            session_worker?(session),
            do: %{entry | key: adapter_key(session)}

      retired
      |> Enum.reject(&match?({:session, _}, Harness.adapter_key_scope(&1.key)))
      |> Enum.filter(&is_binary(&1.sid))
      |> Enum.group_by(& &1.key)
      |> Enum.each(fn {key, sessions} ->
        reap_adapter_sessions(
          db,
          coordinator,
          key,
          Enum.map(sessions, &Map.take(&1, [:session_key, :sid]))
        )
      end)

      if Tightbeam.FeatureFlags.archetype_sandbox?() do
        for %{session: session} <- retired do
          close_sandbox_workers(coordinator, db, session.session_key)
          Tightbeam.Sandbox.unpin_model(session.session_key)
        end
      end

      worker_sessions
      |> Enum.group_by(& &1.placement_key)
      |> Enum.each(fn {placement_key, sessions} ->
        reap_worker_sessions(db, coordinator, placement_key, sessions)
      end)
    rescue
      exception -> best_effort_failed("reap_retired_sessions", :error, exception, __STACKTRACE__)
    catch
      :exit, reason -> best_effort_failed("reap_retired_sessions", :exit, reason, __STACKTRACE__)
    end

    WorkspaceCleanup.kick()

    :ok
  end

  defp reap_worker_sessions(db, coordinator, placement_key, retired) do
    if live_session_on_adapter?(db, placement_key) do
      Enum.each(retired, fn %{key: key, session_key: session_key} ->
        case AdapterCoordinator.close_adapter(coordinator, key) do
          :ok ->
            :ok

          {:error, reason} ->
            EventLog.lifecycle(db, "adapter_park_failed", session_key, inspect(reason))
        end
      end)
    else
      case AdapterCoordinator.close_adapter(coordinator, placement_key) do
        :ok ->
          :ok

        {:error, reason} ->
          EventLog.lifecycle(db, "adapter_park_failed", inspect(placement_key), inspect(reason))
      end
    end
  rescue
    exception -> best_effort_failed("reap_pi_sessions", :error, exception, __STACKTRACE__)
  catch
    :exit, reason -> best_effort_failed("reap_pi_sessions", :exit, reason, __STACKTRACE__)
  end

  defp reap_adapter_sessions(db, coordinator, key, retired) do
    with {:ok, adapter, _generation} <- AdapterCoordinator.adapter_for(coordinator, key) do
      Enum.each(retired, fn %{sid: sid} -> _ = Adapter.close_session(adapter, sid) end)

      if live_session_on_adapter?(db, key) do
        Enum.each(retired, fn %{session_key: session_key} ->
          EventLog.lifecycle(
            db,
            "harness_context_resident",
            session_key,
            "harness context resident until adapter recycle"
          )
        end)
      else
        case AdapterCoordinator.close_adapter(coordinator, key) do
          :ok ->
            :ok

          {:error, reason} = error ->
            EventLog.lifecycle(db, "adapter_park_failed", inspect(key), inspect(reason))
            error
        end
      end
    end
  rescue
    exception -> best_effort_failed("reap_adapter_sessions", :error, exception, __STACKTRACE__)
  catch
    :exit, reason -> best_effort_failed("reap_adapter_sessions", :exit, reason, __STACKTRACE__)
  end

  # Any active session on the harness and host can use any of its accounts.
  defp live_session_on_adapter?(db, {harness, _slot, host}) do
    {:ok, [[count]]} =
      DB.query(
        db,
        "SELECT COUNT(*) FROM sessions WHERE state='active' AND harness=?1 AND host=?2",
        [Atom.to_string(harness), host]
      )

    count > 0
  end

  defp describe_error(error) when is_exception(error), do: Exception.message(error)
  defp describe_error(error), do: inspect(error)

  defp describe_engine(harness, nil), do: "#{harness}"
  defp describe_engine(harness, model), do: "#{harness} (#{Model.describe(model)})"

  defp commit_host_update(db, session, host) do
    case DB.transaction_then(
           db,
           fn txn ->
             [[current_host]] =
               Txn.q(txn, "SELECT host FROM sessions WHERE sessionKey=?1", [
                 session.session_key
               ])

             if current_host != session.host do
               :placement_changed
             else
               Org.set_host_in_txn(txn, session.session_key, host)
               :ok
             end
           end,
           fn txn, result ->
             Tightbeam.Wakes.row_commit_in_txn(txn, [])
             result
           end,
           data_kind: "row-commit-effects"
         ) do
      {:ok, :ok} ->
        :ok

      {:ok, :placement_changed} ->
        {:error, "holder placement changed concurrently"}

      # The transaction consumed the stack; the exception's type is kept.
      {:error, error} ->
        {:error,
         ErrorDiagnostic.diagnosed(
           Exception.message(error),
           ErrorDiagnostic.from_reason(error, operation: "commit_host_update")
         )}
    end
  end

  # The built-in Main stream is seeded on the gateway's own host (see
  # `Tightbeam.MainSession.ensure/3`), so that is the catalog to read. With
  # registry routes the seed resolves its own route; this derived provider is
  # that route's provider, so it adds no separate claim to verify.
  defp default_seed_provider(config, module, ref) do
    defaults = %{harness: module, model: ref, base_dir: config.base_dir}

    case Route.from_defaults(defaults, Placement.local_host_name()) do
      {:ok, route} -> route.provider
      {:error, _denial} -> nil
    end
  end

  defp push_known_model_for_turn(_adapter, _sid, nil), do: :ok

  defp push_known_model_for_turn(adapter, sid, model) do
    case Adapter.apply_model_for_turn(adapter, sid, model) do
      :ok -> :ok
      {:error, reason} -> {:error, {:model_apply_failed, reason}}
    end
  end

  # A fallback is a structural boundary a reader of the CHAT must see: the
  # model's working memory ended here while the visible history did not.
  # Position is the truth: fallback is discovered lazily at turn start, AFTER
  # this turn's echo committed, so the marker lands between echo and reply.
  defp append_session_restart_marker(db, session_key, from, to) do
    case Projection.append_marker(db, session_key, %{
           kind: "session-restart",
           from: from,
           to: to
         }) do
      {:appended, _marker} -> :ok
      _ -> :ok
    end
  end

  # A failed turn with no marker is a prompt that silently vanishes: the
  # echo shows, the indicator clears, and no reply ever comes. The WHY
  # belongs in the chat where the reply would have been.
  # Same shape as SessionLane.error_text/1: a reason that is already a sentence
  # is one, anything else is inspected rather than guessed at.
  defp error_sentence(reason) when is_binary(reason), do: reason

  # G3: never render a raw inspected ACP error map to the operator. A credential auth fault
  # is already reclassified to a named remedy upstream (turn_credential_refusal); any OTHER
  # error map is flattened to the human message/details it carries, falling back to a bounded
  # inspect only when it has no readable text.
  defp error_sentence(reason) when is_map(reason) do
    case error_map_text(reason) do
      "" -> bounded_inspect(reason, 300)
      text -> text
    end
  end

  defp error_sentence(reason), do: inspect(reason)

  @doc false
  def recorded_turn_failure_sentence(error) when is_binary(error) do
    case JSON.decode(error) do
      {:ok, reason} when is_map(reason) -> error_sentence(reason)
      _ -> error
    end
  rescue
    exception ->
      Logger.warning(
        "recorded turn failure could not be rendered (#{ErrorDiagnostic.log_summary(:error, exception)})"
      )

      error
  end

  def recorded_turn_failure_sentence(nil), do: "reason unrecorded"

  defp append_turn_failed_marker(db, session_key, reason),
    do: append_turn_failed_marker(db, session_key, reason, false)

  defp append_turn_failed_marker(db, session_key, reason, unknown_outcome?) do
    warning =
      if unknown_outcome?,
        do: unknown_outcome_warning("interrupted: outcome unknown"),
        else: unknown_outcome_warning(reason)

    append_substrate(
      db,
      session_key,
      "[turn failed]\n\nThe agent could not answer the message above: #{reason}" <> warning
    )
  end

  # An interrupted turn's SIDE EFFECTS are unknown, not undone. Tightbeam's
  # idempotency keys cover tightbeam's own verbs; they say nothing about a
  # shell command the agent had already issued — a `git push`, a deploy, a
  # message send may have completed before the process died. Re-running is
  # correct for `mix test` and dangerous for anything that is not idempotent,
  # so the marker tells the agent to VERIFY rather than assume either way.
  # Only the unknown-outcome case gets this: an ordinary failure with a real
  # reason already knows what happened.
  defp unknown_outcome_warning("interrupted: outcome unknown") do
    "\n\nThat turn's side effects are UNKNOWN, not undone: any command it had already " <>
      "started may have completed. Before repeating anything non-idempotent (pushes, " <>
      "deploys, sends, migrations), check the world for whether it already happened."
  end

  defp unknown_outcome_warning(_reason), do: ""

  # Substrate notices are ordinary transcript records. They are not
  # structural markers; only Projection.append_marker stamps one of
  # the four structured boundary kinds.
  defp append_substrate(db, session_key, content) do
    case Projection.append_substrate(db, session_key, content) do
      {:appended, _notice} -> :ok
      _ -> :ok
    end
  end

  defp role_model_choices_for_failure(db, session, turn, _stage, reason, diagnostic) do
    first_turn? =
      case DB.query(
             db,
             "SELECT seq FROM turns WHERE sessionKey = ?1 ORDER BY seq LIMIT 1",
             [session.session_key]
           ) do
        {:ok, [[seq]]} -> seq == turn.seq
        _ -> false
      end

    if first_turn? and String.starts_with?(session.origin, "user:") and
         model_refusal_for_role_choice?(reason, diagnostic) do
      case DB.query(
             db,
             """
             SELECT detail FROM lifecycle_events
             WHERE subject = ?1 AND kind = 'role_model_choices'
             ORDER BY id DESC LIMIT 1
             """,
             [session.session_key]
           ) do
        {:ok, [[detail]]} ->
          case JSON.decode(detail) do
            {:ok, %{"choices" => choices, "firstModel" => first}}
            when is_list(choices) ->
              if first["model"] == session.model.family and
                   first["context"] == session.model.context and
                   first["effort"] == session.model.effort,
                 do: choices,
                 else: nil

            _ ->
              nil
          end

        _ ->
          nil
      end
    end
  end

  # The refusal record identifies the first-turn model-choice flow. The turn
  # carries the dispatch origin independently of the display-only submitter.
  @doc false
  def model_choice_participant?(db, session_key, user_id) do
    origin = "user:" <> user_id

    case DB.query(
           db,
           "SELECT seq, origin, status FROM turns WHERE sessionKey = ?1 ORDER BY seq DESC LIMIT 1",
           [session_key]
         ) do
      {:ok, [[seq, ^origin, status]]} when status in ["failed", "failed_unknown"] ->
        is_list(stored_role_model_choices(db, session_key, seq))

      _ ->
        false
    end
  end

  defp stored_role_model_choices(db, session_key, turn_seq) do
    case DB.query(
           db,
           """
           SELECT detail FROM lifecycle_events
           WHERE subject = ?1 AND kind = 'role_model_choice_refusal'
           ORDER BY id DESC LIMIT 1
           """,
           [session_key]
         ) do
      {:ok, [[detail]]} ->
        case JSON.decode(detail) do
          {:ok, %{"turnSeq" => ^turn_seq, "choices" => choices}} when is_list(choices) ->
            choices

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp model_refusal_for_role_choice?(reason, diagnostic) do
    phase = if is_map(diagnostic), do: diagnostic["phase"] || diagnostic[:phase]
    config_id = if is_map(diagnostic), do: diagnostic["configId"] || diagnostic[:config_id]

    (phase == "model" and config_id == "model") or
      reason == :model_unavailable or
      match?({:model_apply_failed, :model_unavailable}, reason)
  end

  defp decode_public_error(nil), do: nil

  defp decode_public_error(error) when is_binary(error) do
    case JSON.decode(error) do
      {:ok, %{"code" => code} = decoded} when is_binary(code) -> decoded
      _ -> error
    end
  end

  defp decode_public_error(error), do: error

  defp emit_assignment_change(db, assignment_id, from) do
    best_effort(fn ->
      WorkState.emit(db, assignment_id, from)
      :ok
    end)
  end

  defp emit_item_change(db, work_item_id, kind) do
    best_effort(fn ->
      WorkState.emit_item(db, work_item_id, kind)
      :ok
    end)
  end

  defp best_effort(fun) do
    try do
      fun.()
    rescue
      exception -> best_effort_failed("best_effort", :error, exception, __STACKTRACE__)
    catch
      kind, reason -> best_effort_failed("best_effort", kind, reason, __STACKTRACE__)
    end
  end

  # Best-effort work stays best-effort: the caller still gets :ok. What failed is
  # logged with its type, message and stack instead of vanishing.
  defp best_effort_failed(site, kind, reason, stacktrace) do
    node = ErrorDiagnostic.caught(kind, reason, stacktrace, operation: site, origin: "gateway")
    Logger.warning("#{site} failed; continuing: " <> JSON.encode!(node))
    :ok
  end

  # Assignment stops have their own path so the generic cancel handler and its
  # ACP diagnostics remain owned by the shared cancel implementation.
  defp assignment_stop_turn_result(config, db, call) do
    params = call.params

    with {:ok, assignment_id} <- assignment_stop_id(params[:assignment_id]),
         {:ok, reason} <- assignment_stop_reason(params[:reason]),
         {:ok, session_key} <- assignment_stop_target(db, assignment_id, call.principal) do
      case Tightbeam.SessionLane.stop_assignment_turn(
             session_key,
             assignment_id,
             call.principal,
             reason
           ) do
        {:ok, result} ->
          publish_assignment_stopped_turn(
            config,
            db,
            session_key,
            assignment_id,
            result
          )

        {:error, refusal} ->
          assignment_stop_refusal(refusal)

        :no_lane ->
          %{code: "lane_unavailable", message: "assignment holder lane is unavailable"}
      end
    else
      {:error, code, message} ->
        %{code: code, message: message}
    end
  end

  defp assignment_stop_id(id) when is_binary(id) and id != "", do: {:ok, id}

  defp assignment_stop_id(_),
    do: {:error, "invalid_assignment_id", "assignmentId must be a non-empty string"}

  defp assignment_stop_reason(reason)
       when is_binary(reason) and byte_size(reason) in 1..512 do
    if String.trim(reason) == "",
      do: {:error, "invalid_reason", "reason must contain non-whitespace text"},
      else: {:ok, reason}
  end

  defp assignment_stop_reason(_),
    do: {:error, "invalid_reason", "reason must be 1-512 bytes"}

  defp assignment_stop_target(db, assignment_id, principal) do
    case DB.query(
           db,
           "SELECT holderKey,state,openedByUser,COALESCE(currentOpenerSessionKey,openedBySession) FROM assignments WHERE id=?1",
           [assignment_id]
         ) do
      {:ok, [[holder, assignment_state, opened_by_user, opened_by_session]]} ->
        cond do
          not assignment_stop_opener?(db, principal, opened_by_user, opened_by_session) ->
            {:error, "not_authorized", "only this assignment's opener may stop its running turn"}

          assignment_state != "open" ->
            {:error, "assignment_not_open", "assignment is no longer open"}

          true ->
            {:ok, holder}
        end

      {:ok, []} ->
        {:error, "unknown_assignment", "unknown assignment: #{assignment_id}"}

      {:error, reason} ->
        Logger.warning(
          "assignment stop could not read assignment state (#{ErrorDiagnostic.log_summary(:error, reason)})"
        )

        {:error, "server_error", "could not read assignment state"}
    end
  end

  defp assignment_stop_opener?(_db, {:user, user_id}, user_id, nil) when is_binary(user_id),
    do: true

  defp assignment_stop_opener?(_db, {:session, session_key}, nil, session_key)
       when is_binary(session_key),
       do: true

  defp assignment_stop_opener?(db, {:session, key}, user, nil) do
    case Org.get(db, key) do
      %{owner_user_id: ^user} -> true
      _ -> false
    end
  end

  defp assignment_stop_opener?(_db, {:process, _}, _user, _session), do: true

  defp assignment_stop_opener?(_db, _principal, _opened_by_user, _opened_by_session), do: false

  defp assignment_stop_refusal(:not_assignment_opener),
    do: %{
      code: "not_authorized",
      message: "only this assignment's opener may stop its running turn"
    }

  defp assignment_stop_refusal(:assignment_not_open),
    do: %{code: "assignment_not_open", message: "assignment is no longer open"}

  defp assignment_stop_refusal(:not_running),
    do: %{code: "not_running", message: "assignment has no running turn to stop"}

  defp assignment_stop_refusal(:turn_not_attributed_to_assignment),
    do: %{
      code: "turn_not_attributed",
      message: "current turn is not attributed to this assignment"
    }

  defp assignment_stop_refusal(refusal),
    do: %{code: "stop_refused", message: "assignment turn stop refused: #{refusal}"}

  defp publish_assignment_stopped_turn(
         config,
         db,
         session_key,
         assignment_id,
         %{seq: seq}
       ) do
    acp_cancel =
      with %{} = session <- Org.get(db, session_key) do
        assignment_harness_cancel(config, db, session)
      else
        _ -> :not_sent
      end

    Ledger.mark_published(db, seq)

    %{
      ok: true,
      assignment_id: assignment_id,
      session_key: session_key,
      turn_seq: seq,
      acp_cancel: acp_cancel
    }
  end

  defp assignment_harness_cancel(config, db, session) do
    with %{harness_session_id: sid} <- Org.current_pointer(db, session.session_key),
         coordinator = Map.get(config, :adapter_coordinator, Tightbeam.AdapterCoordinator),
         {:ok, adapter, _gen} <-
           adapter_for_route(coordinator, session, resident_route(db, session), false),
         :ok <-
           Tightbeam.Acp.Conn.notify(Tightbeam.Acp.Adapter.conn(adapter), "session/cancel", %{
             sessionId: sid
           }) do
      :unconfirmed
    else
      {:error, reason} -> harness_cancel_not_sent(:error, reason)
      _ -> :not_sent
    end
  rescue
    exception -> harness_cancel_not_sent(:error, exception)
  catch
    kind, reason -> harness_cancel_not_sent(kind, reason)
  end

  defp harness_cancel_not_sent(kind, reason) do
    Logger.warning(
      "assignment stop could not send the harness cancel (#{ErrorDiagnostic.log_summary(kind, reason)})"
    )

    :not_sent
  end
end
