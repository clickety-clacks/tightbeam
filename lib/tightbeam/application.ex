defmodule Tightbeam.Application do
  @moduledoc """
  Starts the gateway's root supervisor and attaches its runtime subtree after
  preflight. The root uses `:rest_for_one`: diagnostics start before the
  database, and a database restart restarts the children that depend on it.
  Runtime services use a separate `:one_for_one` supervisor.
  """

  use Application

  require Logger
  alias Tightbeam.StartupPhase

  @impl true
  def start(_type, _args) do
    :persistent_term.erase({__MODULE__, :shutdown_deadline})
    :persistent_term.erase({__MODULE__, :draining})
    Tightbeam.AdapterHealthSnapshot.clear(Tightbeam.AdapterCoordinator)
    Tightbeam.SchedulerMisses.init()
    Tightbeam.Wire.UnknownParams.init()

    if Application.get_env(:tightbeam, :autostart, true) do
      config = production_config()

      # ONE refusal is quiet here, and it is the one that was asked for: a first run
      # with no registered harness CLI on PATH (task #23 — measured on a test host from the
      # npm tarball, the most ordinary first-run state there is).
      #
      # This used to also wrap `start_tree/1` in a try/rescue naming two more refusals,
      # a stale database (Schema.ShapeError) and an identity tree missing its refs.
      # NEITHER ARM COULD EVER FIRE, so neither changed any behaviour:
      #
      #   * the identity refusal raises inside `Gateway.preflight/1`, which is called
      #     BEFORE the try — measured, from this repo's own boot:
      #       (ArgumentError) identity repository is missing required refs: ...
      #         gateway.ex:356: Tightbeam.Gateway.preflight/1
      #         application.ex:28: Tightbeam.Application.start/2
      #   * `Schema.ShapeError` is raised by `Schema.ensure_all/1` inside
      #     `Boot.start_link/2`, a SUPERVISED CHILD. A child's raise never reaches the
      #     caller as an exception; `Supervisor.start_link/2` RETURNS
      #     {:error, {:shutdown, {:failed_to_start_child, Tightbeam.Boot, ...}}}.
      #
      # So both states still produced the crash dump the guard existed to prevent, while
      # the code asserted they did not. Making them work would be a new behaviour change
      # with nothing requiring it, so the dead arms are deleted instead: neither state
      # arises on the fresh install this refusal is for. If a quiet refusal is ever
      # wanted for them, it needs its own authority and its own test.
      case StartupPhase.run(:preflight, fn -> Tightbeam.Gateway.preflight(config) end) do
        {:ok, installed} -> config |> apply_installed_defaults(installed) |> start_tree()
        {:error, {:no_harness_cli, message}} -> refuse(message)
      end
    else
      # Test env: unit tests own their supervision; boot the tree explicitly.
      Supervisor.start_link([], strategy: :one_for_one, name: Tightbeam.Supervisor)
    end
  end

  defp start_tree(config) do
    with {:ok, supervisor} <- Supervisor.start_link(children(config), root_opts()) do
      # Before the runtime starts the update sentinel; the install task takes over below.
      Tightbeam.Updates.hold_while(self())

      {runtime_children, bind_owner} =
        Tightbeam.Gateway.runtime_after_preflight(config, &capacity_children/1)

      {:ok, _pid} =
        Supervisor.start_child(
          supervisor,
          runtime_child(runtime_children, bind_owner)
        )

      # LAST, deliberately: Bandit's "Running ... (http)" has already been
      # logged by now, and that line reads as a verdict. On an org that cannot
      # run a single turn it was the wrong one, so the real verdict goes after
      # it. Assembled from what boot already knows; it starts nothing and
      # cannot fail the boot.
      config |> report_readiness() |> Tightbeam.Updates.hold_while()

      {:ok, supervisor}
    end
  end

  defp capacity_children(%{provider_accounts_enabled: true, db: db} = config) do
    :ok = Tightbeam.Capacity.Store.ensure_schema(db)
    [{Tightbeam.Capacity.Service, config}]
  end

  defp capacity_children(_config), do: []

  # AN EXPECTED REFUSAL IS NOT A CRASH.
  #
  # Returning `{:error, _}` from `start/2` is correct OTP, and under `mix run` it reads
  # fine. In a RELEASE it does not: the app is permanent, so application_controller
  # escalates the failed start into "Kernel pid terminated", an {exit,terminating,...}
  # stacktrace, and an `erl_crash.dump` in the install directory. Measured on a test host from
  # the npm tarball with no harness CLI on PATH — the most ordinary first-run state there
  # is ("I installed tightbeam before I installed claude") presented as a kernel panic.
  #
  # So: say the sentence, exit non-zero, write no dump. `System.halt/1` with an integer
  # status does not dump. Nothing has started at this point — preflight refuses before
  # the supervisor exists — so there is nothing to shut down in order.
  #
  # ONLY NAMED, EXPECTED refusals come here. An unexpected exception must still crash
  # loudly with its dump: a real defect that exits quietly is the silence this codebase
  # spent a night removing.
  # NO TEST SEAM. This path had a public `refuse_for_test/1` and a `:refusal_exit`
  # config hook so a unit test could reach the decision without halting the VM. That put
  # a switch in a production-trusted path which, if ever set or leaked, would let a
  # release keep booting past a refusal it had just printed — silence wearing a message,
  # arranged for the convenience of a test. The refusal is now proven the only way it
  # can honestly be proven: by booting the application in a subprocess with no harness
  # CLI on PATH and reading its exit status and stderr (application_refusal_test.exs).
  defp refuse(message) do
    # STDERR FIRST, SYNCHRONOUSLY. `Logger.error/1` is asynchronous and `System.halt/1`
    # does not flush it — measured: the first version of this fix exited 1 with a
    # ZERO-BYTE log, trading a crash dump for silence, which is the worse of the two.
    # The refusal is a sentence for a person, so it goes to stderr like any CLI's would;
    # the Logger call stays for anything capturing structured logs.
    IO.puts(:stderr, message)
    Logger.error(message)
    System.halt(1)
  end

  # Never allowed to break a boot that would otherwise have succeeded: this is a
  # message, and a message that crashes the thing it describes is worse than no
  # message. Failing to SAY the gateway is unready must not itself make it so.
  #
  # Returns the task's pid, or nil when it could not start.
  defp report_readiness(config) do
    # ASYNC on purpose. The catalog refresh boot kicked off is still in flight at
    # this instant, so reading now would report `unknown` on every healthy start.
    # Waiting for a refresh already running is not a new probe, and boot does not
    # wait for us: start/2 has already returned.
    Tightbeam.TurnTaskSupervisor
    |> Task.Supervisor.start_child(fn ->
      # THE GATEWAY INSTALLS ITS OWN ADAPTERS, before it judges readiness.
      #
      # This used to be deferred to "the next session spawn", which on a fresh
      # org is a moment that never arrives: you cannot spawn until you have
      # onboarded, onboarding VERIFIES by starting a runtime, and that runtime
      # needs the adapter only a spawn would have installed. Circular, and every
      # fresh install hit it — a production host twice, on both providers, surfacing as
      # `harness command could not be executed: No such file or directory`
      # (the operator, 2026-08-04). Boot printed the npm command as a "manual
      # fallback"; the only change is that we run it instead of describing it.
      #
      # In the readiness task, not inline: a cold npm install is minutes and boot
      # must not block on the network. Failures log and never stop the gateway —
      # one that serves beats one that refuses to start, and readiness already
      # names a missing adapter.
      Tightbeam.Gateway.install_local_adapters(config)
      Tightbeam.Readiness.await_settled()

      config
      |> Tightbeam.Readiness.summary(Tightbeam.ModelCatalog, Tightbeam.Archetypes.all())
      |> Tightbeam.Readiness.render(config)
      |> Enum.each(&Logger.info/1)
    end)
    |> case do
      {:ok, pid} -> pid
      _not_started -> nil
    end
  rescue
    error ->
      Logger.warning("readiness summary unavailable: #{Exception.message(error)}")
      nil
  catch
    kind, reason ->
      Logger.warning("readiness summary unavailable: #{inspect({kind, reason})}")
      nil
  end

  @doc "The production child list (also started manually by the app test)."
  @spec children() :: [Supervisor.child_spec() | {module(), term()} | module()]
  def children, do: production_config() |> apply_installed_defaults([]) |> children()

  @doc false
  @spec children(Tightbeam.Gateway.config()) ::
          [Supervisor.child_spec() | {module(), term()} | module()]
  def children(config) do
    base_dir = config.base_dir
    db_path = Path.join(base_dir, "state.db")

    # Child-list construction never writes the base. DB admission precedes
    # all startup writes; Boot loads Identity/law before schema/business recovery.

    [
      # R6: init performs no filesystem work, and later sink errors cannot
      # restart the DB. The DB admission still precedes startup writes.
      {Tightbeam.Diagnostics,
       path: Path.join(base_dir, "diagnostics/db-gateway-v1.log"), name: Tightbeam.Diagnostics},
      # The database remains the first domain-state owner.
      database_child(db_path, config),
      # Schema + boot epoch as a transient one-shot after the DB is up.
      {Tightbeam.Boot, config},
      # Lane naming registry and the task supervisor for turn work.
      {Registry, keys: :unique, name: Tightbeam.LaneRegistry},
      {Task.Supervisor, name: Tightbeam.TurnTaskSupervisor},
      {Tightbeam.KnownModels, base_dir: base_dir},
      # Lanes: many cheap independent children -> generous restart intensity.
      {DynamicSupervisor,
       strategy: :one_for_one, name: Tightbeam.LaneSupervisor, max_restarts: 50, max_seconds: 10}
      # LaneManager (reconciler) is started once a runner is composed by the
      # gateway composition root; see Tightbeam.Gateway (E2).
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp database_child(path, config) do
    opts = [
      path: path,
      name: Tightbeam.DB,
      guard_inputs: Map.get(config, :guard_inputs, []),
      payload_root: Application.app_dir(:tightbeam)
    ]

    Supervisor.child_spec({Tightbeam.DB, opts}, start: {__MODULE__, :start_database, [opts]})
  end

  @doc false
  def start_database(opts) do
    with {:ok, owner} = started <-
           StartupPhase.run(:open_database, fn -> Tightbeam.DB.start_link(opts) end) do
      Tightbeam.DBObservation.watch_owner(owner)
      started
    end
  end

  @doc false
  def runtime_child(children) do
    %{
      id: Tightbeam.RuntimeSupervisor,
      start: {Supervisor, :start_link, [children, runtime_opts()]},
      type: :supervisor
    }
  end

  @doc false
  def runtime_child(children, bind_owner),
    do: %{runtime_child(children) | start: {__MODULE__, :start_runtime, [children, bind_owner]}}

  @doc false
  def start_runtime(children, bind_owner) do
    :ok = bind_owner.()

    StartupPhase.run(:start_runtime_services, fn ->
      Supervisor.start_link(children, runtime_opts())
    end)
  end

  defp runtime_opts,
    do: [
      strategy: :one_for_one,
      name: Tightbeam.RuntimeSupervisor,
      max_restarts: 50,
      max_seconds: 30
    ]

  @doc "Root supervisor options — rest_for_one with a tight restart budget."
  @spec root_opts() :: keyword()
  def root_opts,
    do: [strategy: :rest_for_one, name: Tightbeam.Supervisor, max_restarts: 3, max_seconds: 30]

  @doc "True while the gateway is shutting down — lanes refuse new claims."
  @spec draining?() :: boolean()
  def draining?, do: :persistent_term.get({__MODULE__, :draining}, false)

  # THE DEFAULTS COME FROM WHAT THE BOX CAN ACTUALLY RUN — a harness whose CLI
  # is installed AND whose credential is onboarded — not merely what is on PATH.
  #
  # `default_harness` was `hd(Harness.all())` — registry order — and
  # `default_model` was the literal claude-sonnet-5, whatever harness that
  # implied. A codex-only machine therefore placed its first turn on a harness
  # it had never installed, with a model it cannot run, and refused naming a
  # vendor the operator never chose (the operator, 2026-08-04: "what if i'm a codex
  # only user"). The first repair special-cased exactly one INSTALLED binary,
  # but a tester with BOTH CLIs on PATH and ONLY codex onboarded still fell to
  # registry-order claude + claude-sonnet-5 — a dead default whose first turn
  # cannot run (observed in production). Installed is not runnable;
  # installed-AND-onboarded is. Onboarded-ness is read synchronously from disk
  # here (Credentials.kind_at), before the async catalog exists.
  #
  # An operator's explicit choice still wins; this only decides what "no
  # preference" means, and it now means "the harness you can actually run".
  # With NONE of the installed harnesses onboarded we keep the installed-based
  # fallback so boot does not crash — readiness then reports NOT READY and names
  # the gap rather than this code guessing. With two or more runnable, registry
  # order still decides — a real choice between working harnesses, not a broken
  # install.
  @doc false
  @spec apply_installed_defaults(map(), [atom()], keyword()) :: map()
  def apply_installed_defaults(config, installed, opts \\ []) do
    harness =
      Keyword.get_lazy(opts, :harness, fn -> Application.get_env(:tightbeam, :default_harness) end)

    model =
      Keyword.get_lazy(opts, :model, fn -> Application.get_env(:tightbeam, :default_model) end)

    # A harness that borrows its sign-ins is never what an install defaults to
    # while one that owns them is there.
    installed =
      case Enum.reject(
             installed,
             &Tightbeam.Harness.borrows_sign_ins?(Tightbeam.Harness.module!(&1))
           ) do
        [] -> installed
        owners -> owners
      end

    onboarded = Enum.filter(installed, &onboarded_harness?(config.base_dir, &1))
    runnable = if onboarded == [], do: installed, else: onboarded

    chosen =
      cond do
        is_atom(harness) and not is_nil(harness) -> Tightbeam.Harness.module!(harness)
        is_binary(harness) -> Tightbeam.Harness.parse!(harness)
        match?([_only], runnable) -> Tightbeam.Harness.module!(hd(runnable))
        true -> hd(Tightbeam.Harness.all())
      end

    model = model || chosen.default_model()

    if match?([_only], onboarded) and
         is_nil(harness) and Keyword.get(opts, :log?, true) do
      Logger.info(
        "Boot default derived from onboarding: #{chosen.id()} is the only onboarded " <>
          "harness on this machine, so a no-preference boot defaults to #{chosen.id()} " <>
          "with its default model. An explicit default-harness preference overrides this."
      )
    end

    %{config | default_harness: chosen.id(), default_model: model}
  end

  # A native profile can be configured without evidence of a current sign-in.
  defp onboarded_harness?(_base_dir, :antigravity), do: false

  # Onboarded == a credential is present on disk for this harness's provider on
  # THIS machine (synchronous read, boot-safe). `kind_at` returns `:none` when
  # no onboarded credential metadata exists for the provider.
  defp onboarded_harness?(base_dir, id) do
    provider = Tightbeam.Harness.module!(id).credential_provider()
    Tightbeam.Credentials.kind_at(base_dir, provider) != :none
  end

  defp production_config do
    %{
      base_dir: Tightbeam.BaseDir.configured(),
      guard_inputs: Application.get_env(:tightbeam, :live_base_guard, []),
      cwd: Application.get_env(:tightbeam, :cwd, File.cwd!()),
      # 11373: the Expanse's 1373 colonized worlds, plus one for Earth (the operator's
      # port, agreed at project start). The code defaulted to 4321 long after the
      # convention settled, so a bare `tightbeam-gateway` boot landed on a port no
      # client dials — the operator's first clawline connect to a fresh production install
      # failed exactly there (2026-08-04). The default IS the convention now.
      port: Application.get_env(:tightbeam, :port, 11_373),
      default_harness: Tightbeam.Harness.default().id(),
      default_model: Application.get_env(:tightbeam, :default_model),
      max_live_sessions_per_user: Application.get_env(:tightbeam, :max_live_sessions_per_user),
      prod_limit: Application.get_env(:tightbeam, :prod_limit, 3),
      escalation_decision_deadline_ms:
        Application.get_env(:tightbeam, :escalation_decision_deadline_ms, 86_400_000),
      critical_lease_hard_cap_ms:
        Application.get_env(:tightbeam, :critical_lease_hard_cap_ms, 14_400_000),
      onboarding_lease_ms: Application.get_env(:tightbeam, :onboarding_lease_ms, 1_800_000),
      provider_accounts_enabled: Tightbeam.FeatureFlags.read(:provider_accounts_enabled),
      harness_switch_context_enabled:
        Tightbeam.FeatureFlags.read(:harness_switch_context_enabled),
      harness_switch_context: Application.get_env(:tightbeam, :harness_switch_context, %{}),
      credentials_directory: Application.get_env(:tightbeam, :credentials_directory)
    }
  end

  @impl true
  def prep_stop(state) do
    # Graceful drain (deploys must not eat turns): flip the draining flag so
    # lanes claim nothing new, then wait — bounded — for in-flight turns to
    # finish. Whatever is still running after the deadline dies exactly as a
    # crash would (failed_unknown, published with a reason at next boot);
    # queued turns are durable and simply run after the restart.
    :persistent_term.put({__MODULE__, :draining}, true)

    budget = Application.get_env(:tightbeam, :drain_timeout_ms, 90_000)
    deadline = System.monotonic_time(:millisecond) + budget

    :persistent_term.put({__MODULE__, :shutdown_deadline}, deadline)

    # Keep the stamp inside the budget even when draining or acknowledgements
    # use their whole allowance: up to 5 s is reserved for it. A budget too
    # short for that still gives draining and feed acknowledgements half of
    # itself, up to 500 ms, so a short bounded stop still closes feeds in
    # order instead of skipping straight to the stamp.
    work_deadline = shutdown_work_deadline(deadline, budget)
    drain_until(work_deadline)
    Tightbeam.Firehose.Hub.shutdown(Tightbeam.Firehose.Hub, work_deadline)

    # stop/1 runs after the database has stopped, so stamp here.
    with epoch when is_integer(epoch) <- Application.get_env(:tightbeam, :boot_epoch) do
      try do
        Tightbeam.EventLog.clean_shutdown(Tightbeam.DB, epoch, deadline)
      rescue
        error -> Logger.error("clean shutdown stamp failed: #{Exception.message(error)}")
      catch
        kind, reason -> Logger.error("clean shutdown stamp failed: #{inspect({kind, reason})}")
      end
    end

    state
  end

  @doc false
  def shutdown_work_deadline(deadline, budget) do
    work_allowance = max(budget - 5_000, min(500, div(budget, 2)))
    deadline - budget + work_allowance
  end

  @doc false
  def shutdown_deadline(fallback) do
    if draining?(),
      do: min(fallback, :persistent_term.get({__MODULE__, :shutdown_deadline}, fallback)),
      else: fallback
  end

  defp drain_until(deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      Logger.warning("shutdown drain deadline reached")
    else
      poll_drain(deadline)
    end
  end

  defp poll_drain(deadline) do
    running =
      try do
        # Deadline-bounded: a poll that outlived the drain must not extend it.
        # A timeout or error fails this match and is caught below as "nothing
        # running", which ends the drain — the same reading as before.
        {:ok, [[n]]} =
          Tightbeam.DB.query_until(
            Tightbeam.DB,
            "SELECT COUNT(*) FROM turns WHERE status = 'running'",
            [],
            deadline
          )

        n
      catch
        kind, reason ->
          Logger.warning("shutdown drain poll failed: #{inspect({kind, reason})}")
          0
      end

    cond do
      running == 0 ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        Logger.warning("shutdown drain deadline reached with #{running} running turns")

      true ->
        Process.sleep(min(250, max(deadline - System.monotonic_time(:millisecond), 0)))
        drain_until(deadline)
    end
  end
end
