defmodule Tightbeam.GatewayTest do
  alias Tightbeam.GatewayTurnFixture.{AdapterStub, CoordinatorStub}
  use Tightbeam.TestCase, async: false
  alias Tightbeam.HarnessSwitchContext
  alias Tightbeam.Model
  alias Tightbeam.Wire.ChangeSocket

  test "post rejects malformed submitter without changing post authority" do
    post = Tightbeam.Gateway.handlers(%{db: :unused})["post"]

    assert %{code: "invalid_message"} =
             post.(%{params: %{attachments: [], submitter: %{"displayName" => "Avery"}}})

    assert %{code: "invalid_message"} =
             post.(%{
               params: %{
                 attachments: [],
                 submitter: %{"identity" => nil, "displayName" => 17}
               }
             })
  end

  # The committed packaging shim, for the writer→consumer seam test below.
  @shim Path.expand("../packaging/tightbeam-gateway", __DIR__)

  test "handler registry preserves current verbs and rejects invalid effect bindings" do
    handlers = Tightbeam.Gateway.handlers(%{db: :registry_test_unused})
    effects = Tightbeam.Gateway.handler_effects(%{db: :registry_test_unused})

    expected =
      ~w(post wake condition facts-read fact-demand fact-producer-claim fact-producers artifact-record artifact-get artifacts rule waive revoke-waiver withdraw operator-ask operator-rule operator-withdraw decision-requests decision-request decision-requests-catchup approve-device deny-device revoke-device host-env-set host-env-list host-env-unset host-toolchain-set register-host update-clients identity-edit identity-status identity-relearn identity-repoint learn unlearn kungfu-list identity-apply kungfu-scaffold onboard promote-user add-user config holder-prod-report harness-processes role-create role-bind role-rm role-list work-item-create work-item-handoff work-item-get work-item-trace transcript attend execution-map execution-map-select toplines topline topline-create topline-update topline-close topline-reopen topline-link-work topline-unlink-work topline-concern-create topline-concern-link-work topline-concern-unlink-work topline-work-leave-unlinked topline-placement-list work-item-list work-item-update work-item-icebox work-item-reopen work-item-close work-item-fail assign dispatch attest attests check-attest assignment-get revoke-assignment reopen-assignment repair-assignment resume-claim assignments inspect cancel critical spawn tune session-reparent session-custody-transfer assignment-opener-accept session-po-set retire assignment-commitref-correct)

    expected = expected ++ ~w(assess_attachments)

    expected = expected ++ ~w(accounts breathing)

    expected =
      expected ++
        ~w(ask answer return read-marker-set read-marker-clear artifact-content-fetch workspace-cleanup)

    expected =
      expected ++
        ~w(artifact-content-capacity artifact-content-promote artifact-content-tombstone)

    expected =
      expected ++
        ~w(harness-health-observe-other harness-health-resolve-other harness-health-review-other harness-health-close-promotion harness-health-evidence-other harness-health-retry)

    expected =
      expected ++
        ~w(harklight-send harklight-revise harklight-progress harklight-retract harklight-settle harklight-read harklight-ack harklight-reply harklight-result harklight-listener-restore harklight-retry harklight-follow harklight-briefings-catchup harklight-focus harklight-focus-subscribe harklight-show)

    expected =
      expected ++
        ~w(people-send people-update people-reply people-withdraw people-status people-collect people-report people-event people-lookup people-wait)

    expected = expected ++ ~w(clear-stranded settle-turn harness-process-settle retire-withdraw)

    expected =
      expected ++
        ~w(kungfu-setup sentinel-demand sentinel-enable sentinel-disable sentinel-list sentinel-events sentinel-post sentinel-subscribe sentinel-subscriptions sentinel-unsubscribe)

    expected = expected ++ ~w(memento-set mementos)
    expected = expected ++ ~w(rule-set rule-show rule-withdraw)

    expected = expected ++ ~w(work-item-wait work-item-wait-withdraw)

    expected =
      expected ++ ~w(subtree-guidance-set subtree-guidance-withdraw subtree-guidance-show)

    assert Enum.sort(Map.keys(handlers)) == Enum.sort(expected)
    assert Enum.sort(Map.keys(effects)) == Enum.sort(expected)
    assert Enum.all?(Map.values(handlers), &is_function(&1, 1))
    assert effects["reopen-assignment"] == ["assignment.reopened"]
    assert effects["artifact-content-fetch"] == []
    assert effects["workspace-cleanup"] == []

    assert effects["tune"] == [
             "transition.recorded",
             "session.updated",
             "session.harness_changed"
           ]

    assert effects["repair-assignment"] == ["message.created", "session.updated"]
    assert effects["session-po-set"] == ["wake.scheduled"]

    assert effects["wake"] == [
             "wake.scheduled",
             "wake.canceled",
             "wake.fired",
             "message.created",
             "session.updated"
           ]

    assert effects["cancel"] == ["turn.ended", "session.updated"]
    assert effects["settle-turn"] == ["turn.ended", "session.updated"]
    classes = Tightbeam.Gateway.emitted_state_classes(effects)
    assert classes == Enum.sort(Enum.uniq(classes))

    assert Enum.all?(
             ~w(turn.started turn.ended artifact.archived artifact.released),
             &(&1 in classes)
           )

    handler = fn call -> call end

    for invalid <- [
          %{"plain" => handler},
          %{{"bad", ["same", "same"]} => handler},
          %{{"bad", [:not_a_class]} => handler},
          %{{"bad", []} => :not_a_handler},
          %{{"duplicate", []} => handler, {"duplicate", ["turn.ended"]} => handler}
        ] do
      assert_raise ArgumentError, fn -> Tightbeam.Gateway.compile_handler_specs!(invalid) end
    end

    assert %{"valid" => %{handler: ^handler, effects: []}} =
             Tightbeam.Gateway.compile_handler_specs!(%{{"valid", []} => handler})
  end

  test "boot skips provisioning an unconfigured optional harness", ctx do
    host = "testhost"
    Application.put_env(:tightbeam, :local_host_name, host)

    start_supervised!(
      {Tightbeam.Credentials,
       name: Tightbeam.Credentials, base_dir: ctx.catalog_base, machine: host}
    )

    original_path = System.get_env("PATH")
    fake_bin = Path.join(ctx.catalog_base, "fake-bin")
    File.mkdir_p!(fake_bin)
    npm = Path.join(fake_bin, "npm")
    File.write!(npm, "#!/bin/sh\nprintf 'registry unavailable\\n' >&2\nexit 1\n")
    File.chmod!(npm, 0o755)
    System.put_env("PATH", Enum.join([fake_bin, original_path || ""], ":"))

    on_exit(fn ->
      if is_binary(original_path),
        do: System.put_env("PATH", original_path),
        else: System.delete_env("PATH")
    end)

    claude_home = Path.join([ctx.catalog_base, "homes", host, "claude"])
    File.mkdir_p!(claude_home)
    File.write!(Path.join(claude_home, ".credentials.json"), "{}")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok =
                 Tightbeam.Gateway.install_local_adapters(%{
                   base_dir: ctx.catalog_base,
                   db: ctx.db
                 })
      end)

    assert log =~ "adapter provisioning for claude on #{host} did not complete"
    refute log =~ "adapter provisioning for pi on #{host} did not complete"

    lifecycle = Tightbeam.EventLog.lifecycle_events(ctx.db)
    assert Enum.any?(lifecycle, &(&1.subject == "claude@#{host}"))
    refute Enum.any?(lifecycle, &(&1.subject == "pi@#{host}"))
  end

  # How long a COLD runner Task is allowed to take to reach `Adapter.prompt`.
  #
  # One budget rather than three literals, because the three sites that wait on
  # this are the same race and they had drifted apart: after the measurement
  # below, one was raised to 15s and its two structurally identical siblings —
  # same `Task.async(fn -> runner.(...) end)`, same `{:prompt_started, adapter}`
  # — were left at 1s. A budget with no single home gets fixed one site at a
  # time, and the sites that were not in the failing sample keep the number that
  # was already shown to be wrong.
  #
  # MEASURED: at 1s this failed 2 of 5 samples on loaded macOS CI while the SAME
  # runner Task went on to complete (the Task.await below it passes), so the
  # message is sent and received, just later than 1s. #56 gave a bare `node`
  # handshake 1s for the same reason (fdb2a21); a full turn needs more.
  #
  # RE-MEASURED 2026-07-29 under a 5-lane load (load average ~93 on 16 cores),
  # which moved both the number and the explanation:
  #
  #   at 1_000:  4 of 4 runs failed here, and 5 of 5 at the mcp-servers wait
  #   at 15_000: 15498 / 17886 / 21518 ms observed — 2 of 3 samples OVER it
  #
  # The cost is not scheduler contention. A cold turn's identity work is a chain
  # of SEQUENTIAL git subprocess forks — three `rev-parse --verify` for the
  # required refs, one `rev-parse` for the live revision, one `ls-tree` for the
  # guidance set, then one `git show` per fragment, per manifest and per skill —
  # and on this box a single git fork measured 1.6-2.6s (10 samples) at that
  # load. Ten-odd forks is the entire budget. Fork latency scales with machine
  # load, so the headroom here is deliberate rather than fitted to the max.
  #
  # This is a BUDGET because there is no readiness contract to wait on: the
  # runner Task exposes no "started" signal a test can block against (#111). It
  # weakens nothing — assert_receive still fails if the message never arrives.
  @cold_runner_prompt_timeout 60_000

  import ExUnit.CaptureLog

  alias Tightbeam.{
    Archetypes,
    Artifacts,
    Assignments,
    ConnRegistry,
    Credentials,
    DB,
    Devices,
    Dispatch,
    EventLog,
    EffortCheckin,
    Gateway,
    HarnessHealth,
    HarnessProcess,
    Identity,
    Idempotency,
    LaneManager,
    Ledger,
    LocalOpenAi.Providers,
    ModelCatalog,
    NoticeBatcher,
    Org,
    Placement,
    Projection,
    Rails,
    RuleRuntime,
    Roles,
    Rules,
    SessionLane,
    StateResources,
    Wakes,
    WorkItems
  }

  alias Tightbeam.Wire.Payloads

  defmodule LaneDoorbell do
    use GenServer
    def start_link({parent, name}), do: GenServer.start_link(__MODULE__, parent, name: name)
    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)
    def init(parent), do: {:ok, parent}

    def handle_call({:ensure_lane, key}, _from, parent) do
      send(parent, {:ensure_lane, key})
      {:reply, :ok, parent}
    end

    # A session mutation ensures a lane WITHOUT ringing the doorbell. This stub
    # only records it; tests that need a real lane start one themselves, so that
    # the boundary they exercise is a real mailbox rather than a stub's reply.
    def handle_call({:ensure_lane_quiet, key}, _from, parent) do
      send(parent, {:ensure_lane_quiet, key})
      {:reply, :ok, parent}
    end

    # Terminals handed to the lane manager at commit; this stub publishes none.
    def handle_cast({:publish_terminals, _seqs}, parent), do: {:noreply, parent}

    # A lifted park's paced resumes; tests that need lanes started run a real manager.
    def handle_cast({:resume_route, _adapter_key}, parent), do: {:noreply, parent}
    def handle_cast({:resume_lane, _key}, parent), do: {:noreply, parent}
  end

  defmodule LaneWarning do
    def log(%{msg: {:string, message}, meta: %{pid: pid}}, %{config: %{test: pid}}) do
      send(pid, {:lane_warning, IO.chardata_to_string(message)})
    end

    def log(_event, _config), do: :ok
  end

  # Fail only the model re-read in the mutation worker. Validation still uses
  # the real DB, as do the lane and dispatch audit; no production hook is needed.
  defmodule ModelReadFailureDB do
    use GenServer
    def start_link(state), do: GenServer.start_link(__MODULE__, state)

    def init(state) do
      :persistent_term.put({Tightbeam.DB, self()}, :model_read_test_proxy)
      {:ok, state}
    end

    def terminate(_reason, _state), do: :persistent_term.erase({Tightbeam.DB, self()})

    def handle_call(
          {:db_call, envelope, {:query, sql, ["k1"]}} = request,
          {caller, _} = from,
          {db, requester, failure} = state
        ) do
      if caller != requester and String.contains?(sql, "FROM sessions") do
        send(requester, {:model_read_failed, failure})

        case failure do
          :overload ->
            Tightbeam.DBObservation.server(envelope, state, fn ->
              {:reply, {:error, %Tightbeam.DB.Overloaded{}}, state}
            end)

          :timeout ->
            {:noreply, state}

          :exception ->
            Tightbeam.DBObservation.server(envelope, state, fn ->
              {:reply, {:ok, [[:malformed_session_row]]}, state}
            end)
        end
      else
        forward(request, from, db, state)
      end
    end

    def handle_call(request, from, {db, _, _} = state), do: forward(request, from, db, state)
    defp forward(request, _from, db, state), do: {:reply, GenServer.call(db, request), state}
  end

  defmodule RepairCoordinatorStub do
    use GenServer

    def start_link({parent, result}), do: GenServer.start_link(__MODULE__, {parent, result})
    def init(state), do: {:ok, state}

    def handle_call({:close_adapter, key, _cleanup_scope}, from, state),
      do: handle_call({:close_adapter, key}, from, state)

    def handle_call({:close_adapter, key}, _from, {parent, result} = state) do
      send(parent, {:repair_close_adapter, key})
      {:reply, result, state}
    end
  end

  defmodule CancelCoordinatorStub do
    use GenServer

    def start_link({parent, adapter}), do: GenServer.start_link(__MODULE__, {parent, adapter})
    def init(state), do: {:ok, state}

    def handle_call({:adapter_for, key}, _from, {parent, adapter} = state) do
      send(parent, {:cancel_adapter_for, key})
      {:reply, {:ok, adapter, 1}, state}
    end
  end

  defmodule CancelAdapterStub do
    use GenServer

    def start_link(conn), do: GenServer.start_link(__MODULE__, conn)
    def init(conn), do: {:ok, conn}
    def handle_call(:conn, _from, conn), do: {:reply, conn, conn}
  end

  defmodule CancelConnStub do
    use GenServer

    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)
    def init(parent), do: {:ok, parent}

    def handle_cast({:notify, "session/cancel", %{sessionId: sid}}, parent) do
      send(parent, {:acp_session_cancel, sid})
      {:noreply, parent}
    end
  end

  defmodule FenceDeleteRaceDB do
    use GenServer

    def start_link({name, db, parent}),
      do: GenServer.start_link(__MODULE__, {db, parent}, name: name)

    def init({db, parent}), do: {:ok, %{db: db, parent: parent, transaction_count: 0}}

    def handle_call({:transaction, _fun} = request, _from, state) do
      transaction_count = state.transaction_count + 1
      state = %{state | transaction_count: transaction_count}

      state =
        if transaction_count == 3 do
          send(state.parent, {:before_reconciled_fence_delete, self(), transaction_count})

          receive do
            :release_reconciled_fence_delete -> :ok
          after
            5_000 -> raise "timed out waiting to release reconciled fence delete"
          end

          state
        else
          state
        end

      {:reply, GenServer.call(state.db, request), state}
    end

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request), state}
  end

  defmodule CandidateAdapterStub do
    use GenServer
    def start_link(parent), do: GenServer.start_link(__MODULE__, {parent, %{}})
    def init(state), do: {:ok, state}

    def handle_call({:new_session, model, _cwd, _mcp, guidance}, _from, {parent, models}) do
      sid = "candidate-#{map_size(models) + 1}"
      send(parent, {:candidate_created, sid, model})
      send(parent, {:candidate_guidance, sid, guidance})
      {:reply, {:ok, sid}, {parent, Map.put(models, sid, model)}}
    end

    def handle_call({:new_candidate_session, model, cwd, mcp, guidance}, from, state),
      do: handle_call({:new_session, model, cwd, mcp, guidance}, from, state)

    def handle_call({:current_model, sid}, _from, {_parent, models} = state),
      do: {:reply, Map.fetch(models, sid), state}

    def handle_call({:current_model_label, _sid}, _from, state), do: {:reply, nil, state}

    def handle_call({:switchable_models, _sid}, _from, state),
      do: {:reply, {:error, :model_capability_unavailable}, state}

    def handle_call({:knows_session?, sid}, _from, {_parent, models} = state),
      do: {:reply, Map.has_key?(models, sid), state}

    def handle_call({:fast_status, _sid}, _from, state),
      do: {:reply, {:error, :fast_unsupported}, state}

    def handle_call({:close_session, sid, _opts}, from, state),
      do: handle_call({:close_session, sid}, from, state)

    def handle_call({:close_session, sid}, _from, {parent, models}) do
      send(parent, {:candidate_closed, sid})
      {:reply, :ok, {parent, Map.delete(models, sid)}}
    end
  end

  defmodule BlockingCandidateAdapterStub do
    use GenServer

    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)
    def init(parent), do: {:ok, parent}

    def handle_call({:new_candidate_session, _model, _cwd, _mcp, guidance}, _from, parent) do
      send(parent, {:candidate_handoff_ready, guidance})

      receive do
        :allow_candidate -> {:reply, {:ok, "queued-switch-candidate"}, parent}
      after
        60_000 -> raise "timed out waiting for queued harness switch candidate"
      end
    end
  end

  defmodule FailingCandidateAdapterStub do
    use GenServer

    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)
    def init(parent), do: {:ok, parent}

    def handle_call({:knows_session?, _sid}, _from, parent), do: {:reply, false, parent}

    def handle_call({:switchable_models, _sid}, _from, parent),
      do: {:reply, {:error, :model_capability_unavailable}, parent}

    def handle_call({:new_candidate_session, _model, _cwd, _mcp, _guidance}, _from, parent) do
      send(parent, :candidate_prepare_attempted)
      {:reply, {:error, :deliberate_candidate_failure}, parent}
    end
  end

  defmodule ReportedCandidateAdapterStub do
    use GenServer
    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)
    def init(parent), do: {:ok, parent}

    def handle_call({:new_candidate_session, requested, _cwd, _mcp, _guidance}, _from, parent) do
      actual = Model.new("claude-sonnet-4-6")
      send(parent, {:candidate_selected, requested, actual})
      {:reply, {:ok, "candidate-reported"}, parent}
    end

    def handle_call({:knows_session?, "candidate-reported"}, _from, parent),
      do: {:reply, true, parent}

    def handle_call({:current_model, "candidate-reported"}, _from, parent),
      do: {:reply, {:ok, Model.new("claude-sonnet-4-6")}, parent}

    def handle_call({:current_model_label, "candidate-reported"}, _from, parent),
      do: {:reply, "Sonnet 4.6", parent}

    def handle_call({:fast_status, "candidate-reported"}, _from, parent),
      do: {:reply, {:error, :fast_unsupported}, parent}
  end

  defmodule CloseErrorAdapterStub do
    use GenServer
    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)
    def init(parent), do: {:ok, parent}

    def handle_call({:close_session, sid, _opts}, from, state),
      do: handle_call({:close_session, sid}, from, state)

    def handle_call({:close_session, sid}, _from, parent) do
      send(parent, {:close_session_failed, sid})
      {:reply, {:error, :closed}, parent}
    end
  end

  defmodule RejectingCredentialSupervisor do
    use GenServer

    def start_link, do: GenServer.start_link(__MODULE__, nil)
    def init(nil), do: {:ok, nil}

    def handle_call({:start_child, _child}, _from, state),
      do: {:reply, {:error, :deliberate_start_failure}, state}
  end

  defmodule TuneAdapterStub do
    use GenServer

    def start_link({parent, opts}), do: GenServer.start_link(__MODULE__, {parent, opts})
    def init(state), do: {:ok, state}

    def handle_call({:new_session, _model, _cwd, _mcp, _guidance}, _from, {parent, opts} = state) do
      send(parent, :discovery_session_new)

      case Keyword.get(opts, :on_new_session) do
        callback when is_function(callback, 0) -> callback.()
        _ -> :ok
      end

      {:reply, Keyword.get(opts, :new_session_result, {:ok, "review-created"}), state}
    end

    def handle_call(
          {:new_session, model, cwd, mcp, guidance, _request_timeout},
          from,
          state
        ),
        do: handle_call({:new_session, model, cwd, mcp, guidance}, from, state)

    def handle_call({:knows_session?, sid}, _from, {parent, opts} = state) do
      send(parent, {:tune_residency_checked, sid})
      {:reply, Keyword.get(opts, :resident, true), state}
    end

    def handle_call(
          {:apply_model_strict, sid, model, _prior, _deadline},
          _from,
          {parent, opts} = state
        ) do
      send(parent, {:tune_config_applied, sid, model})

      case Keyword.get(opts, :apply_result, {:ok, model}) do
        :exit -> {:stop, :deliberate_adapter_exit, state}
        result -> {:reply, result, state}
      end
    end

    def handle_call({:current_model, _sid}, _from, {_parent, opts} = state),
      do: {:reply, {:ok, Keyword.get(opts, :current_model, Model.new("fable"))}, state}

    def handle_call({:current_model_label, _sid}, _from, state), do: {:reply, nil, state}

    def handle_call({:close_session, sid, _opts}, from, state),
      do: handle_call({:close_session, sid}, from, state)

    def handle_call({:close_session, sid}, _from, {parent, opts} = state) do
      send(parent, {:tune_session_closed, sid})
      {:reply, Keyword.get(opts, :close_result, :ok), state}
    end

    def handle_call({:fast_status, _sid}, _from, state),
      do: {:reply, {:error, :fast_unsupported}, state}

    def handle_call({:switchable_models, sid}, _from, {parent, opts} = state) do
      send(parent, {:switchable_models_read, sid})

      {:reply, Keyword.get(opts, :switchable_models, {:error, :model_capability_unavailable}),
       state}
    end

    def handle_call({:advertised_model_ids, sid}, _from, {parent, opts} = state) do
      send(parent, {:advertised_model_ids_read, sid})

      {:reply, Keyword.get(opts, :advertised_model_ids, {:error, :model_capability_unavailable}),
       state}
    end

    def handle_call({:prompt, _sid, _prompt, _opts}, _from, {parent, _adapter_opts} = state) do
      send(parent, :discovery_prompt)
      {:reply, {:error, :unexpected_discovery_prompt}, state}
    end

    def handle_call(
          {:switch_model_session, sid, model, cwd, mcp_servers, guidance},
          _from,
          {parent, opts} = state
        ) do
      send(parent, {:tune_session_switched, sid, model, cwd, mcp_servers, guidance})

      result =
        Keyword.get_lazy(opts, :switch_result, fn ->
          {:ok, Keyword.get(opts, :switched_sid, "switched-session")}
        end)

      {:reply, result, state}
    end

    def handle_call(
          {:load_session, sid, model, cwd, mcp_servers, guidance},
          _from,
          {parent, opts} = state
        ) do
      send(parent, {:tune_session_loaded, sid, model, cwd, mcp_servers, guidance})
      {:reply, Keyword.get(opts, :load_result, {:ok, model}), state}
    end

    def handle_call(
          {:new_candidate_session, model, _cwd, _mcp, _guidance},
          _from,
          {parent, _opts} = state
        ) do
      send(parent, {:tune_session_created, model})
      {:reply, {:ok, "replacement-session"}, state}
    end
  end

  defmodule FastTuneAdapterStub do
    use GenServer
    def start_link(parent), do: GenServer.start_link(__MODULE__, {parent, "off"})
    def init(state), do: {:ok, state}

    def handle_call({:knows_session?, _sid}, _from, state), do: {:reply, true, state}

    def handle_call({:fast_status, _sid}, _from, {_parent, fast} = state),
      do: {:reply, {:ok, %{fast: fast, option_id: "fast"}}, state}

    def handle_call({:current_model, _sid}, _from, state),
      do: {:reply, {:ok, Model.new("fable")}, state}

    def handle_call({:current_model_label, _sid}, _from, state), do: {:reply, nil, state}

    def handle_call({:apply_fast, sid, requested}, _from, {parent, _fast}) do
      send(parent, {:fast_applied, sid, requested})
      {:reply, {:ok, %{fast: requested, option_id: "fast"}}, {parent, requested}}
    end
  end

  defmodule SlowConnAdapterStub do
    use GenServer

    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)
    def init(parent), do: {:ok, parent}

    def handle_call(:conn, from, parent) do
      send(parent, {:cancel_conn_waiting, self()})

      receive do
        :release_cancel_conn -> GenServer.reply(from, parent)
      end

      {:noreply, parent}
    end
  end

  defmodule IdentityApplyAdapterStub do
    use GenServer
    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)
    def init(parent), do: {:ok, parent}

    # A resident session: the adapter still holds it and answers a bounce.
    def handle_call({:knows_session?, _sid}, _from, parent), do: {:reply, true, parent}

    def handle_call({:close_session, sid, _opts}, from, state),
      do: handle_call({:close_session, sid}, from, state)

    def handle_call({:close_session, sid}, _from, parent) do
      send(parent, {:identity_apply_close, sid})
      {:reply, :ok, parent}
    end

    def handle_call(
          {:load_session, sid, model, cwd, mcp_servers, guidance},
          _from,
          parent
        ) do
      send(parent, {:identity_apply_load, sid, model, cwd, mcp_servers, guidance})
      {:reply, {:ok, model}, parent}
    end
  end

  defmodule LoadWithoutOwnerReadAdapterStub do
    use GenServer

    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)
    def init(parent), do: {:ok, parent}

    def handle_call({:knows_session?, sid}, _from, parent) do
      send(parent, {:load_apply_residency, sid})
      {:reply, false, parent}
    end

    def handle_call({:load_session, sid, model, _cwd, _mcp, _guidance}, _from, parent) do
      send(parent, {:canonical_model_pushed_on_load, sid, model})
      {:reply, {:ok, model}, parent}
    end

    def handle_call(
          {:load_session, sid, model, cwd, mcp, guidance, _request_timeout},
          from,
          parent
        ),
        do: handle_call({:load_session, sid, model, cwd, mcp, guidance}, from, parent)

    def handle_call({:new_session, _model, _cwd, _mcp, _guidance}, _from, parent) do
      send(parent, :unexpected_load_apply_new_session)
      {:reply, {:ok, "unexpected"}, parent}
    end

    def handle_call({:prompt, _sid, _prompt, _opts}, _from, parent) do
      send(parent, :load_without_owner_read_prompted)
      {:reply, {:ok, %{text: "continued", stop_reason: "end_turn"}}, parent}
    end
  end

  defmodule UnknownDefaultAdapterStub do
    use GenServer

    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)
    def init(parent), do: {:ok, parent}

    def handle_call({:new_session, model, _cwd, _mcp, _guidance}, _from, parent) do
      send(parent, {:unknown_new_session, model})
      {:reply, {:ok, "default-session"}, parent}
    end

    def handle_call(
          {:new_session, model, cwd, mcp, guidance, _request_timeout},
          from,
          parent
        ),
        do: handle_call({:new_session, model, cwd, mcp, guidance}, from, parent)

    def handle_call({:knows_session?, _sid}, _from, parent), do: {:reply, false, parent}

    def handle_call({:load_session, sid, model, _cwd, _mcp, _guidance}, _from, parent) do
      send(parent, {:unknown_load_lost, sid, model})
      {:reply, {:error, :session_lost}, parent}
    end

    def handle_call(
          {:load_session, sid, model, cwd, mcp, guidance, _request_timeout},
          from,
          parent
        ),
        do: handle_call({:load_session, sid, model, cwd, mcp, guidance}, from, parent)

    def handle_call({:current_model, "default-session"}, _from, parent) do
      send(parent, :default_model_captured)
      {:reply, {:ok, Model.new("harness-default")}, parent}
    end

    def handle_call({:prompt, "default-session", _prompt, _opts}, _from, parent) do
      send(parent, :default_session_prompted)
      {:reply, {:ok, %{text: "continued", stop_reason: "end_turn"}}, parent}
    end
  end

  setup context do
    if context[:cold_gateway], do: %{}, else: start_memory_fixture()
  end

  defp start_memory_fixture do
    db = :"gateway_db_#{System.unique_integer([:positive])}"
    registry = :"gateway_registry_#{System.unique_integer([:positive])}"
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    start_supervised!({ConnRegistry, name: registry})
    # Named globally, like CoordinatorStub: a prompt delivery reaches its lane
    # manager through `config[:lane_manager] || Tightbeam.LaneManager`, so the
    # default has to resolve to something for every test that delivers one.
    lane = start_supervised!({LaneDoorbell, {self(), Tightbeam.LaneManager}})
    # Production always has this (Application.children/0); the test env boots no
    # tree, and the lane-boundary paths look a session's lane up by name.
    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})

    catalog_base =
      Path.join(System.tmp_dir!(), "gateway-catalog-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join([catalog_base, "homes", "testhost", "claude"]))

    File.write!(
      Path.join([catalog_base, "homes", "testhost", "claude", ".credentials.json"]),
      ~s({"claudeAiOauth":{"accessToken":"test-token"}})
    )

    claude_models =
      JSON.encode!(%{
        data: [
          %{
            id: "claude-fable-5",
            display_name: "Claude Fable 5",
            max_input_tokens: 200_000,
            capabilities: %{effort: %{}}
          },
          %{
            id: "claude-sonnet-4-6",
            display_name: "Claude Sonnet 4.6",
            max_input_tokens: 200_000,
            capabilities: %{effort: %{}}
          }
        ]
      })

    start_supervised!({
      ModelCatalog,
      # Every catalog probe that runs a script: codex on both localities, claude
      # on satellites. Tests that register a host get a catalog for it without an
      # ssh ever leaving this machine.
      base_dir: catalog_base,
      db: db,
      credential_status: fn _provider -> :onboarded end,
      credential_kind: fn _provider -> :subscription end,
      claude_fetch: fn _, _ -> {:ok, claude_models} end,
      sh: fn command ->
        case catalog_probe_harness(command) do
          :claude -> catalog_reply(claude_models)
          :codex -> catalog_reply(codex_models())
        end
      end
    })

    await_catalog("claude")
    await_catalog("codex")
    await_catalog("fixture")

    on_exit(fn ->
      File.rm_rf!(catalog_base)
    end)

    {:paired, device} =
      Devices.pair(db, %{
        device_id: "carla-device",
        claimed_name: "Carla",
        platform: nil,
        model: nil
      })

    Org.create(db, %{
      session_key: "k1",
      display_name: "Carla session",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    {:ok, _ref, nil} =
      ConnRegistry.register(registry, %{
        pid: self(),
        user_id: "carla",
        device_id: "d1",
        is_admin: false,
        subscriptions: MapSet.new(["chat"])
      })

    Rules.load!(catalog_base, Map.keys(Gateway.handlers(%{db: db})))

    %{db: db, registry: registry, lane: lane, catalog_base: catalog_base, device: device}
  end

  @tag recipient_readiness: true
  test "readiness admits one priority-ordered turn across aliases and resolves moved roles",
       ctx do
    alias Tightbeam.{Projection, Roles, Wakes}

    Org.create(ctx.db, %{
      session_key: "k2",
      display_name: "Second",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    Roles.create!(ctx.db, "recipient-r", "carla", "k1")
    Roles.create!(ctx.db, "recipient-q", "carla", "k1")

    busy =
      for key <- ["k1", "k2"] do
        {:appended, message} =
          Projection.append(ctx.db, %{session_key: key, role: "user", content: "hold readiness"})

        {:ok, seq} =
          Ledger.enqueue(ctx.db, %{
            session_key: key,
            message_id: message.id,
            origin: "user:carla",
            prompt: message.content
          })

        {:ok, turn} = Ledger.claim_next(ctx.db, key, "alias-readiness")
        assert turn.seq == seq
        turn
      end

    inputs = [
      {"direct-a", "k1", nil, "fyi"},
      {"role-r", "k1", "recipient-r", "blocker"},
      {"role-q", "k1", "recipient-q", "algedonic"},
      {"direct-b", "k2", nil, "fyi"},
      {"user-a", "k1", nil, "fyi"}
    ]

    sources =
      for {prompt, key, role, class} <- inputs do
        Wakes.schedule(ctx.db, %{
          session_key: key,
          target_role: role,
          origin: "user:carla",
          prompt: prompt,
          due_at: 0,
          class: class,
          target_user_id: if(prompt == "user-a", do: "carla")
        })
      end

    [direct_a, role_r, role_q, direct_b, user_a] = sources
    attachment = %{"name" => "original.png", "url" => "attachment://original"}

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               NoticeBatcher.persist_source_attachments_in_txn(txn, direct_a.wake_id, [attachment])
             end)

    assert NoticeBatcher.recover(ctx.db) == []

    assert Enum.all?(sources, fn wake -> NoticeBatcher.source_refs(ctx.db, wake.wake_id) == [] end)

    assert :ok = Roles.bind(ctx.db, "recipient-r", "k2")
    # Enrollment revisions and address aliases are provenance, not a delay gate.
    assert {:ok, []} =
             DB.query(
               ctx.db,
               "SELECT name FROM sqlite_master WHERE name='notice_delivery_policies'"
             )

    for turn <- busy do
      assert :ok =
               Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    end

    opts = [conn_registry: ctx.registry, lane_manager: ctx.lane]

    drains =
      for _ <- 1..2 do
        Task.async(fn ->
          NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1000, opts)
        end)
      end

    assert drains |> Enum.flat_map(&Task.await/1) |> Enum.uniq() |> length() == 2

    assert {:ok, [["k1", a_id, a_prompt], ["k2", b_id, b_prompt]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,wakeId,prompt FROM turns WHERE status='queued' ORDER BY sessionKey"
             )

    assert a_prompt =~ "direct-a"
    assert a_prompt =~ "role-q"
    assert a_prompt =~ "user-a"
    refute a_prompt =~ "role-r"
    refute a_prompt =~ "direct-b"
    assert b_prompt =~ "role-r"
    assert b_prompt =~ "direct-b"
    refute b_prompt =~ "direct-a"
    refute b_prompt =~ "role-q"
    assert :binary.match(a_prompt, "role-q") < :binary.match(a_prompt, "direct-a")
    assert :binary.match(b_prompt, "role-r") < :binary.match(b_prompt, "direct-b")

    for {wake, carrier} <- [
          {direct_a, a_id},
          {role_q, a_id},
          {user_a, a_id},
          {role_r, b_id},
          {direct_b, b_id}
        ] do
      assert [%{delivery_wake_id: ^carrier, member_state: "included", batch_state: "delivered"}] =
               NoticeBatcher.source_refs(ctx.db, wake.wake_id)

      assert Wakes.get(ctx.db, wake.wake_id).prompt == wake.prompt
      assert Wakes.get(ctx.db, wake.wake_id).target_role == wake.target_role
    end

    assert {:ok, [["user:carla"]]} =
             DB.query(
               ctx.db,
               "SELECT sourceAddress FROM wakes WHERE wakeId=?1",
               [user_a.wake_id]
             )

    assert {:ok, [[encoded]]} =
             DB.query(
               ctx.db,
               "SELECT attachments FROM messages WHERE id=(SELECT messageId FROM turns WHERE wakeId=?1)",
               [a_id]
             )

    assert JSON.decode!(encoded) == [attachment]

    assert {:ok, [[nil], [nil]]} =
             DB.query(
               ctx.db,
               "SELECT roleRef FROM turns WHERE status='queued' ORDER BY sessionKey"
             )

    assert NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1000, opts) == []
  end

  @tag recipient_readiness: true
  test "an idle post joins an eligible role batch with its own row when the role moves", ctx do
    alias Tightbeam.{Roles, Wakes}

    Org.create(ctx.db, %{
      session_key: "k2",
      display_name: "Second",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    Roles.create!(ctx.db, "post-recipient", "carla", "k2")

    source =
      Wakes.schedule(ctx.db, %{
        session_key: "k2",
        target_role: "post-recipient",
        origin: "user:carla",
        prompt: "urgent role source",
        due_at: 0,
        class: "blocker"
      })

    assert :ok = Roles.bind(ctx.db, "post-recipient", "k1")

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "SELECT name FROM sqlite_master WHERE name='notice_delivery_policies'"
             )

    post = Gateway.handlers(%{db: ctx.db})["post"]

    call = %{
      session_key: "k1",
      origin: "user:carla",
      params: %{
        content: "new direct post",
        device_id: "alias-post-device",
        client_message_id: "alias-post-1",
        submitter: %{"identity" => nil, "displayName" => "Avery"}
      }
    }

    assert %{ack: "alias-post-1"} = post.(call)

    assert {:ok, [[post_wake_id]]} =
             DB.query(ctx.db, "SELECT wakeId FROM wakes WHERE prompt='new direct post'")

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM messages WHERE clientMessageId='alias-post-1'"
             )

    assert %{dedupe: "duplicate"} = post.(call)

    assert [carrier] =
             NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1000,
               conn_registry: ctx.registry,
               lane_manager: ctx.lane
             )

    assert {:ok,
            [
              [
                human_message_id,
                "user",
                "new direct post",
                "user:carla",
                "alias-post-device",
                "alias-post-1"
              ]
            ]} =
             DB.query(
               ctx.db,
               "SELECT id,role,content,sender,deviceId,clientMessageId FROM messages WHERE clientMessageId='alias-post-1'"
             )

    assert {:ok, [["k1", carrier_message_id, "queued", prompt]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,messageId,status,prompt FROM turns WHERE wakeId=?1",
               [carrier]
             )

    refute carrier_message_id == human_message_id
    assert prompt =~ "urgent role source"
    assert prompt =~ "new direct post"
    assert prompt =~ "[from Avery]\n\nnew direct post"
    assert prompt =~ ~r/urgent role source.*new direct post/s

    assert %{submitter: %{"identity" => nil, "displayName" => "Avery"}} =
             Tightbeam.Projection.get(ctx.db, human_message_id)

    assert %{"submitter" => %{"identity" => nil, "displayName" => "Avery"}} =
             ctx.db
             |> StateResources.query_message(human_message_id)
             |> StateResources.message()

    for wake_id <- [source.wake_id, post_wake_id] do
      assert [
               %{
                 delivery_wake_id: ^carrier,
                 batch_state: "delivered",
                 member_state: "included"
               }
             ] = NoticeBatcher.source_refs(ctx.db, wake_id)
    end

    assert Wakes.get(ctx.db, source.wake_id).session_key == "k2"
    assert Wakes.get(ctx.db, source.wake_id).target_role == "post-recipient"
    assert %{dedupe: "duplicate"} = post.(call)
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM messages WHERE clientMessageId='alias-post-1'"
             )
  end

  @tag recipient_readiness: true
  test "unclaimed address carriers regroup without rewriting committed or unknown-effect history",
       ctx do
    alias Tightbeam.{Roles, Wakes}

    Org.create(ctx.db, %{
      session_key: "k2",
      display_name: "Second",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    Roles.create!(ctx.db, "legacy-recipient", "carla", "k2")

    direct =
      Wakes.schedule(ctx.db, %{
        session_key: "k1",
        origin: "user:carla",
        prompt: "original direct",
        due_at: 0,
        class: "fyi"
      })

    role =
      Wakes.schedule(ctx.db, %{
        session_key: "k2",
        target_role: "legacy-recipient",
        origin: "agent:k2",
        creator_session_key: "k2",
        prompt: "original role",
        due_at: 0,
        class: "blocker"
      })

    at = System.system_time(:millisecond) + 1000

    historical =
      for source <- [direct, role] do
        # A captured-development transport is historical input, never a new
        # admission route. Seed its frozen bytes before exercising real recovery.
        batch_id = "legacy-batch:" <> source.wake_id
        carrier = "legacy-carrier:" <> source.wake_id
        frozen = "original frozen transport\n" <> source.prompt

        {:ok, [[address, scope]]} =
          DB.query(
            ctx.db,
            "SELECT sourceAddress,sourceVisibilityScope FROM wakes WHERE wakeId=?1",
            [source.wake_id]
          )

        Wakes.schedule(ctx.db, %{
          wake_id: carrier,
          session_key: source.session_key,
          target_role: source.target_role,
          origin: "process:tightbeam",
          prompt: frozen,
          due_at: at,
          class: "fyi",
          digest: true,
          target_gate: source.target_gate
        })

        assert {:ok, _} =
                 DB.query(
                   ctx.db,
                   """
                   INSERT INTO notice_batches(batchId,recipientAddress,sessionKey,targetRole,
                     visibilityScope,policyRevision,state,dueAt,openedAt,sealedAt,releaseCause,
                     deliveryToken,envelope,envelopeSha256,deliveryWakeId,memberCount,renderedBytes)
                   VALUES(?1,?2,?3,?4,?5,'old-dev-revision','delivery_pending',?6,?7,?8,'idle',?9,?10,?11,?12,1,?13)
                   """,
                   [
                     batch_id,
                     address,
                     source.session_key,
                     source.target_role,
                     scope,
                     source.due_at,
                     source.created_at,
                     at,
                     "legacy-token:" <> source.wake_id,
                     frozen,
                     Base.encode16(:crypto.hash(:sha256, frozen), case: :lower),
                     carrier,
                     byte_size(frozen)
                   ]
                 )

        assert {:ok, _} =
                 DB.query(
                   ctx.db,
                   """
                   INSERT INTO notice_batch_members(memberId,batchId,sourceWakeId,policyRef,
                     recipientAddress,visibilityScope,publicationSeq,policyRevision,senderPrincipal,
                     cause,class,payload,renderedBytes,state,addedAt)
                   VALUES(?1,?2,?3,?4,?5,?6,1,'old-dev-revision',?7,'wake','fyi',?8,?9,'included',?10)
                   """,
                   [
                     "legacy-member:" <> source.wake_id,
                     batch_id,
                     source.wake_id,
                     NoticeBatcher.policy_ref(source.wake_id),
                     address,
                     scope,
                     source.origin,
                     source.prompt,
                     byte_size(source.prompt),
                     source.created_at
                   ]
                 )

        assert {:ok, [[0]]} =
                 DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [carrier])

        {source, carrier, NoticeBatcher.batch(ctx.db, batch_id)}
      end

    assert :ok = Roles.bind(ctx.db, "legacy-recipient", "k1")
    opts = [conn_registry: ctx.registry, lane_manager: ctx.lane]
    assert [carrier] = NoticeBatcher.recover(ctx.db, at, opts)

    assert {:ok, [[seq, "k1", prompt]]} =
             DB.query(ctx.db, "SELECT seq,sessionKey,prompt FROM turns", [])

    assert prompt =~ "original direct"
    assert prompt =~ "original role"
    assert :binary.match(prompt, "original role") < :binary.match(prompt, "original direct")

    for {source, old_carrier, frozen} <- historical do
      assert old_carrier != carrier
      assert Wakes.get(ctx.db, old_carrier).state == "fired"

      assert {:ok, [[0]]} =
               DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [old_carrier])

      batch = NoticeBatcher.batch(ctx.db, frozen.batch_id)
      assert batch.state == "delivery_failed"
      assert batch.envelope == frozen.envelope
      assert batch.envelope_sha256 == frozen.envelope_sha256
      assert batch.terminal_cause == "recipient-readiness-regroup"

      assert Enum.count(
               NoticeBatcher.source_refs(ctx.db, source.wake_id),
               &(&1.member_state == "included" and &1.delivery_wake_id == carrier)
             ) == 1

      assert Enum.count(
               NoticeBatcher.source_refs(ctx.db, source.wake_id),
               &(&1.member_state == "canceled" and &1.delivery_wake_id == old_carrier)
             ) == 1

      assert Wakes.get(ctx.db, source.wake_id).prompt == source.prompt
      assert Wakes.get(ctx.db, source.wake_id).target_role == source.target_role
    end

    [frozen] =
      NoticeBatcher.source_refs(ctx.db, direct.wake_id)
      |> Enum.filter(&(&1.delivery_wake_id == carrier))

    committed = NoticeBatcher.batch(ctx.db, frozen.batch_id)
    assert {:ok, turn} = Ledger.claim_next(ctx.db, "k1", "unknown-effect-carrier")
    assert turn.seq == seq

    assert :ok =
             Ledger.finish(ctx.db, seq, "failed_unknown", "unknown effects",
               owner_lease: turn.owner_lease
             )

    assert {:ok, [[bounce_id, "k2", "pending", bounce_prompt]]} =
             DB.query(
               ctx.db,
               "SELECT wakeId,sessionKey,state,prompt FROM wakes WHERE wakeId LIKE 'w_unresponsive_%' AND sessionKey='k2'"
             )

    assert bounce_prompt =~ "the recipient's lane is down"
    assert [bounce_carrier] = NoticeBatcher.recover(ctx.db, at, opts)
    assert bounce_carrier != carrier

    assert {:ok, [[^bounce_id]]} =
             DB.query(
               ctx.db,
               "SELECT sourceWakeId FROM notice_batch_members WHERE batchId=(SELECT batchId FROM notice_batches WHERE deliveryWakeId=?1)",
               [bounce_carrier]
             )

    assert NoticeBatcher.batch(ctx.db, frozen.batch_id) == committed
    assert {:ok, [[2]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")
  end

  @tag recipient_readiness: true
  test "Codex oversized source ends while healthy notices deliver in the same drain", ctx do
    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE sessions SET harness='codex',provider='openai' WHERE sessionKey='k1'"
             )

    assert Org.get(ctx.db, "k1").harness == "codex"
    # The priority source alone consumes the scalar limit; its real carrier
    # wrapper makes it indivisible and oversized, independently of member count.
    oversized_payload = String.duplicate("🙂", 1_048_576)
    assert length(String.to_charlist(oversized_payload)) == 1_048_576
    assert byte_size(oversized_payload) == 4 * 1_048_576

    sender = Org.personal_session_key("carla")

    Org.create(ctx.db, %{
      session_key: sender,
      display_name: "Sender",
      kind: "main",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    sources =
      for i <- 1..51 do
        Tightbeam.Wakes.schedule(ctx.db, %{
          session_key: "k1",
          origin: "user:carla",
          prompt: if(i == 51, do: oversized_payload, else: "source #{i}"),
          due_at: 0,
          class: if(i == 51, do: "algedonic", else: "fyi")
        })
      end

    assert [carrier] =
             NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1000,
               conn_registry: ctx.registry,
               lane_manager: ctx.lane
             )

    assert length(sources) == 51
    oversized_id = List.last(sources).wake_id
    assert Tightbeam.Wakes.get(ctx.db, oversized_id).state == "canceled"
    assert NoticeBatcher.source_refs(ctx.db, oversized_id) == []

    for wake <- Enum.drop(sources, -1) do
      current = Tightbeam.Wakes.get(ctx.db, wake.wake_id)
      assert current.state == "fired"
      assert current.prompt == wake.prompt
      assert current.session_key == "k1"

      assert [%{delivery_wake_id: ^carrier, member_state: "included", batch_state: "delivered"}] =
               NoticeBatcher.source_refs(ctx.db, wake.wake_id)
    end

    assert {:ok, [[^carrier, prompt]]} =
             DB.query(ctx.db, "SELECT wakeId,prompt FROM turns WHERE sessionKey='k1'")

    refute prompt =~ oversized_payload

    assert {:ok, [["consumer_unavailable", "scheduler_delivery", "no_replacement"]]} =
             DB.query(
               ctx.db,
               "SELECT reasonKind,causalSourceKind,outcomeKind FROM wake_cancellations WHERE wakeId=?1",
               [oversized_id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM messages WHERE sessionKey=?1 AND clientMessageId=?2",
               [sender, "wake-undeliverable:#{oversized_id}"]
             )

    assert {:ok, [[detail]]} =
             DB.query(
               ctx.db,
               "SELECT detail FROM lifecycle_events WHERE kind='notice_source_submission_too_large' AND subject=?1",
               [oversized_id]
             )

    assert [_, chars] =
             Regex.run(
               ~r/^receiver=codex textChars=(\d+) limitChars=1048576 recipient=k1$/,
               detail
             )

    assert String.to_integer(chars) > 1_048_576
  end

  @tag recipient_readiness: true
  test "a busy post remains a deduplicated editable source until the recipient is ready", ctx do
    {:appended, current_message} =
      Tightbeam.Projection.append(ctx.db, %{
        session_key: "k1",
        role: "user",
        content: "current running work",
        sender: "session:k1"
      })

    {:ok, current_seq} =
      Tightbeam.Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: current_message.id,
        origin: "session:k1",
        prompt: "current running work"
      })

    assert {:ok, %{seq: ^current_seq, owner_lease: lease}} =
             Tightbeam.Ledger.claim_next(ctx.db, "k1", "post-batch-test")

    start_supervised!({Tightbeam.Firehose.Hub, name: Tightbeam.Firehose.Hub})

    :ok =
      Tightbeam.Firehose.Hub.register(Tightbeam.Firehose.Hub, self(), %{
        mode: :subscribed,
        db: ctx.db,
        user_id: "carla",
        is_admin: false
      })

    :ok =
      Tightbeam.Firehose.Hub.subscribe(Tightbeam.Firehose.Hub, self(), "waiting-human-post", %{
        "classes" => ["message.created"],
        "sessionKey" => "k1"
      })

    post = Gateway.handlers(gateway_config(ctx.catalog_base, ctx.db, 0))["post"]

    asset =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        "carla",
        "image/png",
        "diagram.png",
        <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3>>
      )

    attachment = attachment_ref(asset, "diagram.png")

    call = %{
      session_key: "k1",
      origin: "user:carla",
      params: %{
        content: "queued human message",
        device_id: "post-device",
        client_message_id: "post-queued-1",
        attachments: [attachment]
      }
    }

    human_origin = call.origin

    assert %{ack: "post-queued-1"} = post.(call)

    assert_receive {:firehose_notice,
                    %{"class" => "message.created", "payload" => accepted_message}}

    assert accepted_message["role"] == "user"
    assert accepted_message["sender"] == human_origin
    assert accepted_message["deviceId"] == "post-device"
    assert accepted_message["clientMessageId"] == "post-queued-1"

    assert accepted_message["attachments"] == [
             Map.put(attachment, "delivery", %{"outcome" => "pending", "reason" => nil})
           ]

    assert is_nil(accepted_message["turnSeq"])
    refute Map.has_key?(accepted_message, "turnIncludesHuman")
    refute accepted_message["isBatchCarrier"]
    accepted_message_id = accepted_message["id"]
    :ok = Tightbeam.Firehose.Hub.delivered(Tightbeam.Firehose.Hub, self())

    assert {:ok, [[^accepted_message_id, "user", ^human_origin, "post-device", "post-queued-1"]]} =
             DB.query(
               ctx.db,
               """
               SELECT id, role, sender, deviceId, clientMessageId
               FROM messages
               WHERE clientMessageId = ?1
               """,
               ["post-queued-1"]
             )

    assert {:ok, [[source_wake_id, "pending", "queued human message", "fyi", ^human_origin]]} =
             DB.query(
               ctx.db,
               """
               SELECT wakeId, state, prompt, class, origin
               FROM wakes
               WHERE prompt = 'queued human message'
               """
             )

    assert {:ok, [["k1", "post-device", "post-queued-1", source_wake_id]]} =
             DB.query(
               ctx.db,
               """
               SELECT json_extract(sourceClientIdentity, '$.targetSessionKey'),
                      json_extract(sourceClientIdentity, '$.deviceId'),
                      json_extract(sourceClientIdentity, '$.clientMessageId'),
                      json_extract(sourceClientIdentity, '$.sourceWakeId')
               FROM wakes
               WHERE wakeId = ?1
               """,
               [source_wake_id]
             )

    assert {:ok, [[encoded_attachments]]} =
             DB.query(
               ctx.db,
               "SELECT sourceAttachments FROM wakes WHERE wakeId=?1",
               [source_wake_id]
             )

    assert JSON.decode!(encoded_attachments) == [attachment]

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE messages SET sender=NULL WHERE id=?1",
               [accepted_message_id]
             )

    assert {:ok, [[nil]]} =
             DB.query(ctx.db, "SELECT sender FROM messages WHERE id=?1", [accepted_message_id])

    notice_sources =
      for content <- ["first ready notice", "second ready notice"] do
        Tightbeam.Wakes.schedule(ctx.db, %{
          session_key: "k1",
          origin: "process:tightbeam",
          prompt: content,
          due_at: System.system_time(:millisecond),
          class: "fyi"
        })
      end

    assert {:ok, [["running"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [current_seq])

    assert {:ok, []} =
             DB.query(ctx.db, "SELECT seq FROM turns WHERE sessionKey='k1' AND status='queued'")

    assert NoticeBatcher.recover(ctx.db) == []

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM messages WHERE clientMessageId='post-queued-1'"
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE wakeId=?1 AND json_extract(sourceClientIdentity,'$.deviceId')='post-device' AND json_extract(sourceClientIdentity,'$.clientMessageId')='post-queued-1'",
               [source_wake_id]
             )

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM notice_batch_members WHERE sourceWakeId=?1", [
               source_wake_id
             ])

    assert %{dedupe: "duplicate"} = post.(call)

    assert %{dedupe: "conflict"} =
             post.(put_in(call, [:params, :content], "different payload"))

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wakes WHERE prompt='queued human message'")

    assert :ok =
             Tightbeam.Ledger.finish(ctx.db, current_seq, "delivered", nil, owner_lease: lease)

    [carrier_id] =
      Tightbeam.NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1_000,
        conn_registry: ctx.registry,
        lane_manager: ctx.lane
      )

    assert {:ok,
            [
              [
                human_message_id,
                "user",
                "queued human message",
                nil,
                "post-device",
                "post-queued-1",
                encoded_attachments
              ]
            ]} =
             DB.query(
               ctx.db,
               "SELECT id,role,content,sender,deviceId,clientMessageId,attachments FROM messages WHERE clientMessageId=?1",
               ["post-queued-1"]
             )

    assert human_message_id == accepted_message_id

    assert JSON.decode!(encoded_attachments) == [attachment]

    assert {:ok, []} =
             DB.query(ctx.db, "SELECT seq FROM turns WHERE wakeId=?1", [source_wake_id])

    assert {:ok, [["delivered", 3]]} =
             DB.query(
               ctx.db,
               "SELECT state,memberCount FROM notice_batches WHERE deliveryWakeId=?1",
               [carrier_id]
             )

    assert {:ok, [["member-rows-v1"]]} =
             DB.query(
               ctx.db,
               "SELECT chatMessageFormat FROM notice_batches WHERE deliveryWakeId=?1",
               [carrier_id]
             )

    assert {:ok,
            [
              [
                carrier_message_id,
                "user",
                "process:tightbeam",
                batched_content,
                carrier_attachments
              ]
            ]} =
             DB.query(
               ctx.db,
               "SELECT m.id,m.role,m.sender,m.content,m.attachments FROM messages m JOIN turns t ON t.messageId=m.id WHERE t.wakeId=?1",
               [carrier_id]
             )

    assert JSON.decode!(carrier_attachments) == [attachment]
    assert batched_content =~ "first ready notice"
    assert batched_content =~ "second ready notice"
    assert batched_content =~ "queued human message"

    assert {:ok, [[carrier_turn_seq]]} =
             DB.query(ctx.db, "SELECT seq FROM turns WHERE wakeId=?1", [carrier_id])

    assert_receive {:firehose_notice,
                    %{"class" => "message.created", "payload" => human_payload} = human_notice}

    assert human_payload["id"] == accepted_message_id
    assert human_payload["role"] == "user"
    assert human_payload["sender"] == human_origin
    assert human_payload["turnSeq"] == carrier_turn_seq
    assert human_payload["turnIncludesHuman"]
    assert human_payload["rowVersion"] > accepted_message["rowVersion"]
    assert human_notice["refs"]["messageId"] == human_message_id
    assert human_notice["payload"]["deviceId"] == "post-device"
    assert human_notice["payload"]["clientMessageId"] == "post-queued-1"
    assert_message_notice_matches_rest!(ctx.db, human_notice)
    :ok = Tightbeam.Firehose.Hub.delivered(Tightbeam.Firehose.Hub, self())

    assert_receive {:firehose_notice, %{"class" => "message.created"} = carrier_notice}
    assert carrier_notice["refs"]["messageId"] == carrier_message_id
    assert carrier_notice["payload"]["isBatchCarrier"]
    assert String.starts_with?(carrier_notice["payload"]["sender"], "process:")
    assert is_nil(carrier_notice["payload"]["deviceId"])
    assert is_nil(carrier_notice["payload"]["clientMessageId"])
    assert_message_notice_matches_rest!(ctx.db, carrier_notice)
    :ok = Tightbeam.Firehose.Hub.delivered(Tightbeam.Firehose.Hub, self())
    :sys.get_state(Tightbeam.Firehose.Hub)

    for notice <- notice_sources do
      assert [
               %{
                 delivery_wake_id: ^carrier_id,
                 batch_state: "delivered",
                 member_state: "included"
               }
             ] = NoticeBatcher.source_refs(ctx.db, notice.wake_id)
    end

    assert [
             %{
               delivery_wake_id: ^carrier_id,
               batch_state: "delivered",
               member_state: "included"
             }
           ] = NoticeBatcher.source_refs(ctx.db, source_wake_id)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM turns WHERE wakeId=?1 AND status='queued'",
               [carrier_id]
             )

    assert %{dedupe: "duplicate"} = post.(call)

    assert %{dedupe: "conflict"} =
             post.(put_in(call, [:params, :content], "different payload"))

    :sys.get_state(Tightbeam.Firehose.Hub)
    refute_receive {:firehose_notice, %{"class" => "message.created"}}, 0

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM messages WHERE clientMessageId='post-queued-1'"
             )
  end

  @tag recipient_readiness: true
  test "untyped carriers remain visible beside separate human batch rows", ctx do
    owner = "test-owner"
    session = "test-session"
    now = System.system_time(:millisecond)

    assert {:ok, []} =
             DB.query(ctx.db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES(?1,0,?2)", [
               owner,
               now
             ])

    Org.create(ctx.db, %{
      session_key: session,
      display_name: "Chat test session",
      owner_user_id: owner,
      origin: "user:" <> owner,
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    human_content = "human message in the batch"
    second_human_content = "second human message in the batch"
    agent_content = "agent notice in the batch"
    human_sender = "user:" <> owner

    human_source =
      Wakes.schedule(ctx.db, %{
        session_key: session,
        origin: "user:" <> owner,
        prompt: human_content,
        due_at: now,
        class: "fyi"
      })

    second_human_source =
      Wakes.schedule(ctx.db, %{
        session_key: session,
        origin: "user:" <> owner,
        prompt: second_human_content,
        due_at: now,
        class: "fyi"
      })

    agent_source =
      Wakes.schedule(ctx.db, %{
        session_key: session,
        origin: "agent:another-session",
        prompt: agent_content,
        due_at: now,
        class: "fyi"
      })

    image_bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3>>
    second_image_bytes = <<255, 216, 255, 1, 2, 3, 4>>

    image_asset =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "image/png",
        "diagram.png",
        image_bytes
      )

    second_image_asset =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "image/jpeg",
        "second.jpg",
        second_image_bytes
      )

    attachment = %{
      "assetId" => image_asset.asset_id,
      "mimeType" => "image/png",
      "filename" => "diagram.png",
      "size" => image_asset.size
    }

    second_attachment = %{
      "assetId" => second_image_asset.asset_id,
      "mimeType" => "image/jpeg",
      "filename" => "second.jpg",
      "size" => second_image_asset.size
    }

    identity = %{
      "targetSessionKey" => session,
      "deviceId" => "chat-device",
      "clientMessageId" => "human-batch-message",
      "sourceWakeId" => human_source.wake_id,
      "payloadSha256" => Base.encode16(:crypto.hash(:sha256, human_content), case: :lower),
      "createdAt" => human_source.created_at
    }

    second_identity = %{
      "targetSessionKey" => session,
      "deviceId" => "chat-device",
      "clientMessageId" => "second-human-batch-message",
      "sourceWakeId" => second_human_source.wake_id,
      "payloadSha256" => Base.encode16(:crypto.hash(:sha256, second_human_content), case: :lower),
      "createdAt" => second_human_source.created_at
    }

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               :ok =
                 NoticeBatcher.persist_source_client_in_txn(txn, human_source.wake_id, identity)

               :ok =
                 NoticeBatcher.persist_source_client_in_txn(
                   txn,
                   second_human_source.wake_id,
                   second_identity
                 )

               NoticeBatcher.persist_source_attachments_in_txn(
                 txn,
                 human_source.wake_id,
                 [attachment]
               )

               NoticeBatcher.persist_source_attachments_in_txn(
                 txn,
                 second_human_source.wake_id,
                 [second_attachment]
               )
             end)

    {:appended, accepted_human} =
      Projection.append(ctx.db, %{
        session_key: session,
        role: "user",
        content: human_content,
        timestamp: human_source.created_at,
        sender: human_sender,
        device_id: "chat-device",
        client_message_id: "human-batch-message",
        attachments: [attachment]
      })

    {:appended, accepted_second_human} =
      Projection.append(ctx.db, %{
        session_key: session,
        role: "user",
        content: second_human_content,
        timestamp: second_human_source.created_at,
        sender: human_sender,
        device_id: "chat-device",
        client_message_id: "second-human-batch-message",
        attachments: [second_attachment]
      })

    start_supervised!({Tightbeam.Firehose.Hub, name: Tightbeam.Firehose.Hub})

    :ok =
      Tightbeam.Firehose.Hub.register(Tightbeam.Firehose.Hub, self(), %{
        mode: :subscribed,
        db: ctx.db,
        user_id: owner,
        is_admin: false
      })

    :ok =
      Tightbeam.Firehose.Hub.subscribe(Tightbeam.Firehose.Hub, self(), "chat-session", %{
        "classes" => ["message.created", "turn.queued", "turn.started", "wake.scheduled"],
        "sessionKey" => session
      })

    carrier_id = "test-batch-carrier"
    envelope = Enum.join([human_content, second_human_content, agent_content], "\n")

    _carrier =
      Wakes.schedule(ctx.db, %{
        wake_id: carrier_id,
        session_key: session,
        origin: "process:tightbeam",
        prompt: envelope,
        due_at: now,
        class: "fyi",
        digest: true
      })

    assert {:ok, [[recipient_address, visibility_scope]]} =
             DB.query(
               ctx.db,
               "SELECT sourceAddress,sourceVisibilityScope FROM wakes WHERE wakeId=?1",
               [human_source.wake_id]
             )

    batch_id = "test-batch"
    delivery_token = "test-delivery-token"
    policy_revision = NoticeBatcher.policy_revision()
    envelope_hash = Base.encode16(:crypto.hash(:sha256, envelope), case: :lower)

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO notice_batches(batchId,recipientAddress,sessionKey,targetRole,
                 visibilityScope,policyRevision,state,dueAt,openedAt,sealedAt,releaseCause,
                 deliveryToken,envelope,envelopeSha256,deliveryWakeId,memberCount,renderedBytes)
               VALUES(?1,?2,?3,NULL,?4,?5,'delivery_pending',?6,?7,?7,'idle',?8,?9,?10,?11,3,?12)
               """,
               [
                 batch_id,
                 recipient_address,
                 session,
                 visibility_scope,
                 policy_revision,
                 now,
                 human_source.created_at,
                 delivery_token,
                 envelope,
                 envelope_hash,
                 carrier_id,
                 byte_size(envelope)
               ]
             )

    for {source, publication_seq} <-
          Enum.with_index([human_source, second_human_source, agent_source], 1) do
      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 """
                 INSERT INTO notice_batch_members(memberId,batchId,sourceWakeId,policyRef,
                   recipientAddress,visibilityScope,publicationSeq,policyRevision,senderPrincipal,
                   cause,class,payload,renderedBytes,state,addedAt)
                 VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,'wake','fyi',?10,?11,'included',?12)
                 """,
                 [
                   "test-batch-member-#{publication_seq}",
                   batch_id,
                   source.wake_id,
                   NoticeBatcher.policy_ref(source.wake_id),
                   recipient_address,
                   visibility_scope,
                   publication_seq,
                   policy_revision,
                   source.origin,
                   source.prompt,
                   byte_size(source.prompt),
                   source.created_at
                 ]
               )
    end

    assert :appended =
             Gateway.deliver_prompt(session, "process:tightbeam", envelope,
               db: ctx.db,
               wake_id: carrier_id,
               sender: "process:tightbeam",
               fire_wake_in_txn: true,
               conn_registry: ctx.registry,
               lane_manager: ctx.lane
             )

    assert {:ok, [[turn_seq, "queued", "process:tightbeam", queued_prompt, "batch", 3]]} =
             DB.query(
               ctx.db,
               "SELECT seq,status,origin,prompt,triggerSource,batchMemberCount " <>
                 "FROM turns WHERE wakeId=?1",
               [carrier_id]
             )

    assert queued_prompt =~ human_content
    assert queued_prompt =~ second_human_content
    assert queued_prompt =~ agent_content

    assert {:ok, [[carrier_message_id]]} =
             DB.query(ctx.db, "SELECT messageId FROM turns WHERE seq=?1", [turn_seq])

    prompt_turn = %{seq: turn_seq, message_id: carrier_message_id, prompt: queued_prompt}

    assert [
             %{type: "text", text: first_label},
             %{type: "image", mimeType: "image/png", data: first_data},
             %{type: "text", text: second_label},
             %{type: "image", mimeType: "image/jpeg", data: second_data}
           ] =
             Gateway.turn_prompt_content(
               ctx.db,
               prompt_turn,
               session,
               "claude",
               ctx.catalog_base
             )

    assert first_label =~ "[1] attachment 1"
    assert first_label =~ "diagram.png"
    assert second_label =~ "[2] attachment 1"
    assert second_label =~ "second.jpg"
    assert Base.decode64!(first_data) == image_bytes
    assert Base.decode64!(second_data) == second_image_bytes

    assert Gateway.turn_prompt_content(
             ctx.db,
             %{seq: -1, message_id: "missing-message", prompt: "text only"},
             session,
             "claude",
             ctx.catalog_base
           ) == "text only"

    {:appended, attachment_only} =
      Projection.append(ctx.db, %{
        session_key: session,
        role: "user",
        content: "",
        attachments: [attachment]
      })

    assert [
             %{type: "text", text: attachment_only_label},
             %{type: "image", mimeType: "image/png", data: attachment_only_data}
           ] =
             Gateway.turn_prompt_content(
               ctx.db,
               %{seq: -1, message_id: attachment_only.id, prompt: ""},
               session,
               "codex",
               ctx.catalog_base
             )

    assert attachment_only_label != ""
    assert attachment_only_label =~ "diagram.png"
    assert Base.decode64!(attachment_only_data) == image_bytes

    assert [
             %{type: "text", text: pi_label},
             %{type: "image", mimeType: "image/png", data: pi_data}
           ] =
             Gateway.turn_prompt_content(
               ctx.db,
               %{seq: -1, message_id: attachment_only.id, prompt: ""},
               session,
               "pi",
               ctx.catalog_base
             )

    assert pi_label =~ "diagram.png"
    assert Base.decode64!(pi_data) == image_bytes

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [carrier_id])

    first_human_notice =
      receive_firehose_notice_matching!(Tightbeam.Firehose.Hub, fn notice ->
        payload = notice["payload"] || %{}

        notice["class"] == "message.created" and
          payload["clientMessageId"] == "human-batch-message"
      end)

    pending_attachment =
      Map.put(attachment, "delivery", %{"outcome" => "pending", "reason" => nil})

    assert %{
             "payload" => %{
               "role" => "user",
               "sender" => ^human_sender,
               "deviceId" => "chat-device",
               "clientMessageId" => "human-batch-message",
               "attachments" => [^pending_attachment],
               "turnSeq" => ^turn_seq,
               "turnIncludesHuman" => true
             }
           } = first_human_notice

    refute first_human_notice["payload"]["isBatchCarrier"]

    human_message_id = first_human_notice["payload"]["id"]
    assert human_message_id == accepted_human.id
    :ok = Tightbeam.Firehose.Hub.delivered(Tightbeam.Firehose.Hub, self())

    second_human_notice =
      receive_firehose_notice_matching!(Tightbeam.Firehose.Hub, fn notice ->
        payload = notice["payload"] || %{}

        notice["class"] == "message.created" and
          payload["clientMessageId"] == "second-human-batch-message"
      end)

    assert %{
             "payload" => %{
               "role" => "user",
               "sender" => ^human_sender,
               "deviceId" => "chat-device",
               "clientMessageId" => "second-human-batch-message",
               "turnSeq" => ^turn_seq,
               "turnIncludesHuman" => true
             }
           } = second_human_notice

    second_human_message_id = second_human_notice["payload"]["id"]
    assert second_human_message_id == accepted_second_human.id
    :ok = Tightbeam.Firehose.Hub.delivered(Tightbeam.Firehose.Hub, self())

    carrier_notice =
      receive_firehose_notice_matching!(Tightbeam.Firehose.Hub, fn notice ->
        payload = notice["payload"] || %{}

        notice["class"] == "message.created" and payload["sender"] == "process:tightbeam"
      end)

    assert carrier_notice["payload"]["turnIncludesHuman"]
    refute carrier_notice["payload"]["isBatchCarrier"]

    carrier_message_id = carrier_notice["payload"]["id"]
    :ok = Tightbeam.Firehose.Hub.delivered(Tightbeam.Firehose.Hub, self())

    assert {:ok, %{seq: ^turn_seq} = batch_turn} =
             Ledger.claim_next(ctx.db, session, "batch-turn")

    assert %{
             "class" => "turn.started",
             "payload" => %{
               "status" => "running",
               "origin" => "process:tightbeam",
               "sessionKey" => ^session,
               "seq" => ^turn_seq,
               "triggerSource" => "batch",
               "batchMemberCount" => 3
             }
           } =
             receive_firehose_notice_matching!(Tightbeam.Firehose.Hub, fn notice ->
               notice["class"] == "turn.started" and
                 get_in(notice, ["payload", "seq"]) == turn_seq
             end)

    :ok = Tightbeam.Firehose.Hub.delivered(Tightbeam.Firehose.Hub, self())
    :ok = Tightbeam.Firehose.Hub.unsubscribe(Tightbeam.Firehose.Hub, self(), "chat-session")
    base_socket_seq = Tightbeam.Firehose.Hub.sequence(Tightbeam.Firehose.Hub, self())
    token = "caption-test-token"

    socket_state = %ChangeSocket{
      phase: :live,
      user_id: owner,
      principal_kind: :user,
      principal_id: owner,
      credential_digest: :crypto.hash(:sha256, token),
      deps: %{
        db: ctx.db,
        firehose_hub: Tightbeam.Firehose.Hub,
        model_catalog: %{},
        cli_token: token
      }
    }

    assert {:ok, socket_state} =
             ChangeSocket.handle_in(
               {JSON.encode!(%{
                  "type" => "subscribe",
                  "subscriptionId" => "caption",
                  "filters" => %{"classes" => ["turn."], "sessionKey" => session}
                }), opcode: :text},
               socket_state
             )

    assert_receive {:firehose_control, ready}, 1_000

    assert {:push, {:text, ready_frame}, socket_state} =
             ChangeSocket.handle_info({:firehose_control, ready}, socket_state)

    assert JSON.decode!(ready_frame) == %{
             "type" => "subscription_ready",
             "subscriptionId" => "caption"
           }

    assert_receive {:firehose_notice, snapshot_notice}, 1_000

    assert {:push, {:text, snapshot_frame}, socket_state} =
             ChangeSocket.handle_info({:firehose_notice, snapshot_notice}, socket_state)

    assert %{
             "type" => "change",
             "schemaVersion" => 2,
             "subscriptionId" => "caption",
             "seq" => snapshot_seq,
             "class" => "turn.started",
             "resource" => "turns",
             "op" => "upsert",
             "refs" => %{"turnSeq" => ^turn_seq, "sessionKey" => ^session},
             "payload" => %{
               "seq" => ^turn_seq,
               "status" => "running",
               "triggerSource" => "batch",
               "batchMemberCount" => 3
             }
           } = JSON.decode!(snapshot_frame)

    assert snapshot_seq == base_socket_seq + 1

    :ok = Tightbeam.Firehose.Hub.unsubscribe(Tightbeam.Firehose.Hub, self(), "caption")

    buffered_subscription_id = "caption-buffered"
    subscription_filters = %{"classes" => ["turn."], "sessionKey" => session}

    :ok =
      Tightbeam.Firehose.Hub.begin_subscribe(
        Tightbeam.Firehose.Hub,
        self(),
        buffered_subscription_id,
        subscription_filters
      )

    assert :ok =
             Ledger.finish(ctx.db, turn_seq, "delivered", nil,
               owner_lease: batch_turn.owner_lease
             )

    :ok =
      Tightbeam.Firehose.Hub.finish_subscribe(
        Tightbeam.Firehose.Hub,
        self(),
        buffered_subscription_id,
        []
      )

    assert_receive {:firehose_control, buffered_ready}, 1_000

    assert {:push, {:text, buffered_ready_frame}, socket_state} =
             ChangeSocket.handle_info({:firehose_control, buffered_ready}, socket_state)

    assert JSON.decode!(buffered_ready_frame) == %{
             "type" => "subscription_ready",
             "subscriptionId" => buffered_subscription_id
           }

    assert_receive {:firehose_notice, ended_notice}, 1_000

    assert {:push, {:text, ended_frame}, socket_state} =
             ChangeSocket.handle_info({:firehose_notice, ended_notice}, socket_state)

    assert %{
             "type" => "change",
             "schemaVersion" => 2,
             "subscriptionId" => "caption-buffered",
             "seq" => ended_seq,
             "class" => "turn.ended",
             "resource" => "turns",
             "op" => "upsert",
             "refs" => %{"turnSeq" => ^turn_seq, "sessionKey" => ^session},
             "payload" => %{"seq" => ^turn_seq, "status" => "delivered"}
           } = JSON.decode!(ended_frame)

    assert ended_seq == base_socket_seq + 2

    assert {:push, [{:text, heartbeat_frame}, {:ping, <<>>}], heartbeat_state} =
             ChangeSocket.handle_info(:firehose_heartbeat, socket_state)

    assert JSON.decode!(heartbeat_frame) == %{"type" => "heartbeat", "seq" => base_socket_seq + 2}

    Process.cancel_timer(heartbeat_state.heartbeat_timer)

    human_row = StateResources.query_message(ctx.db, human_message_id)
    assert human_row.role == "user"
    assert human_row.at == human_source.created_at
    assert human_row.device_id == "chat-device"
    assert human_row.client_message_id == "human-batch-message"
    assert human_row.turn_seq == turn_seq
    assert human_row.turn_includes_human
    assert StateResources.message(human_row)["turnIncludesHuman"]
    refute StateResources.message(human_row)["isBatchCarrier"]

    carrier_row = StateResources.query_message(ctx.db, carrier_message_id)
    refute StateResources.message(carrier_row)["isBatchCarrier"]

    second_human_row = StateResources.query_message(ctx.db, second_human_message_id)
    assert second_human_row.role == "user"
    assert second_human_row.at == second_human_source.created_at
    assert second_human_row.device_id == "chat-device"
    assert second_human_row.client_message_id == "second-human-batch-message"
    assert second_human_row.turn_seq == turn_seq
    assert second_human_row.turn_includes_human

    {:appended, human_reply} =
      Projection.append(ctx.db, %{
        session_key: session,
        role: "assistant",
        content: "reply to the batch",
        sender: "tightbeam",
        reply_to_message_id: carrier_message_id
      })

    human_reply_row = StateResources.query_message(ctx.db, human_reply.id)
    assert human_reply_row.turn_seq == turn_seq
    assert human_reply_row.turn_includes_human

    {:appended, agent_message} =
      Projection.append(ctx.db, %{
        session_key: session,
        role: "user",
        content: "agent only prompt",
        sender: "agent:another-session"
      })

    {:ok, agent_turn_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: session,
        message_id: agent_message.id,
        origin: "agent:another-session",
        prompt: "agent only prompt"
      })

    {:appended, agent_reply} =
      Projection.append(ctx.db, %{
        session_key: session,
        role: "assistant",
        content: "reply to the agent",
        sender: "tightbeam",
        reply_to_message_id: agent_message.id
      })

    agent_reply_row = StateResources.query_message(ctx.db, agent_reply.id)
    assert agent_reply_row.turn_seq == agent_turn_seq
    refute agent_reply_row.turn_includes_human
    refute StateResources.message(agent_reply_row)["turnIncludesHuman"]

    agent_turn = StateResources.query_turn_by_seq(ctx.db, agent_turn_seq)
    assert StateResources.turn(agent_turn)["triggerSource"] == "agent"
    assert is_nil(StateResources.turn(agent_turn)["batchMemberCount"])

    {:appended, other_user_message} =
      Projection.append(ctx.db, %{
        session_key: session,
        role: "user",
        content: "message from a different user",
        sender: "user:other-owner"
      })

    {:ok, other_user_turn_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: session,
        message_id: other_user_message.id,
        origin: "user:other-owner",
        prompt: "message from a different user"
      })

    other_user_row = StateResources.query_message(ctx.db, other_user_message.id)
    assert other_user_row.turn_seq == other_user_turn_seq
    refute other_user_row.turn_includes_human
    assert StateResources.message(other_user_row)["turnIncludesHuman"] == false

    plan = StateResources.message_query_plan(ctx.db, human_message_id)

    assert Enum.any?(plan, fn [_id, _parent, _not_used, detail] ->
             String.contains?(detail, "SEARCH source USING INDEX notice_source_client_identity") and
               length(Regex.scan(~r/=\?/, detail)) == 3
           end),
           inspect(plan)

    assert Enum.any?(plan, fn [_id, _parent, _not_used, detail] ->
             String.contains?(detail, "SEARCH human USING INDEX messages_client_dedupe")
           end),
           inspect(plan)

    refute Enum.any?(plan, fn [_id, _parent, _not_used, detail] ->
             String.contains?(detail, "SCAN turns") or String.contains?(detail, "SCAN t ")
           end)

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE turns SET triggerSource=NULL,batchMemberCount=NULL,isBatchCarrier=NULL WHERE seq=?1",
               [turn_seq]
             )

    refute StateResources.message(StateResources.query_message(ctx.db, carrier_message_id))[
             "isBatchCarrier"
           ]
  end

  @tag recipient_readiness: true
  test "a proven member-row carrier is typed when a batch has no human members", ctx do
    session = "k1"
    now = System.system_time(:millisecond)

    source =
      Tightbeam.Wakes.schedule(ctx.db, %{
        session_key: session,
        origin: "agent:another-session",
        prompt: "agent-only batch member",
        due_at: now,
        class: "fyi"
      })

    carrier_id = "member-row-format-empty-human-carrier"
    envelope = "agent-only carrier envelope"

    Tightbeam.Wakes.schedule(ctx.db, %{
      wake_id: carrier_id,
      session_key: session,
      origin: "process:tightbeam",
      prompt: envelope,
      due_at: now,
      class: "fyi",
      digest: true
    })

    assert {:ok, [[recipient_address, visibility_scope]]} =
             DB.query(
               ctx.db,
               "SELECT sourceAddress,sourceVisibilityScope FROM wakes WHERE wakeId=?1",
               [source.wake_id]
             )

    batch_id = "member-row-format-empty-human-batch"

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO notice_batches(batchId,recipientAddress,sessionKey,targetRole,
                 visibilityScope,policyRevision,state,dueAt,openedAt,sealedAt,releaseCause,
                 deliveryToken,envelope,envelopeSha256,deliveryWakeId,memberCount,
                 chatMessageFormat,renderedBytes)
               VALUES(?1,?2,?3,NULL,?4,?5,'delivery_pending',?6,?7,?7,'idle',?8,?9,?10,?11,1,
                 'member-rows-v1',?12)
               """,
               [
                 batch_id,
                 recipient_address,
                 session,
                 visibility_scope,
                 NoticeBatcher.policy_revision(),
                 now,
                 source.created_at,
                 "member-row-format-token",
                 envelope,
                 Base.encode16(:crypto.hash(:sha256, envelope), case: :lower),
                 carrier_id,
                 byte_size(envelope)
               ]
             )

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO notice_batch_members(memberId,batchId,sourceWakeId,policyRef,
                 recipientAddress,visibilityScope,publicationSeq,policyRevision,senderPrincipal,
                 cause,class,payload,renderedBytes,state,addedAt)
               VALUES(?1,?2,?3,?4,?5,?6,1,?7,?8,'wake','fyi',?9,?10,'included',?11)
               """,
               [
                 "member-row-format-agent-member",
                 batch_id,
                 source.wake_id,
                 NoticeBatcher.policy_ref(source.wake_id),
                 recipient_address,
                 visibility_scope,
                 NoticeBatcher.policy_revision(),
                 source.origin,
                 source.prompt,
                 byte_size(source.prompt),
                 source.created_at
               ]
             )

    assert :appended =
             Gateway.deliver_prompt(session, "process:tightbeam", envelope,
               db: ctx.db,
               wake_id: carrier_id,
               sender: "process:tightbeam",
               fire_wake_in_txn: true,
               conn_registry: ctx.registry,
               lane_manager: ctx.lane
             )

    assert {:ok, [[turn_seq, message_id]]} =
             DB.query(ctx.db, "SELECT seq,messageId FROM turns WHERE wakeId=?1", [carrier_id])

    message = StateResources.query_message(ctx.db, message_id) |> StateResources.message()
    assert message["isBatchCarrier"]
    assert message["turnIncludesHuman"] == false

    turn = StateResources.query_turn_by_seq(ctx.db, turn_seq) |> StateResources.turn()
    assert turn["triggerSource"] == "batch"
    assert turn["batchMemberCount"] == 1
  end

  @tag recipient_readiness: true
  test "retrying an idle post after its direct turn starts does not stage a second delivery",
       ctx do
    start_supervised!(
      Supervisor.child_spec({ConnRegistry, name: Tightbeam.ConnRegistry},
        id: :direct_post_retry_registry
      )
    )

    post = Gateway.handlers(%{db: ctx.db})["post"]

    call = %{
      session_key: "k1",
      origin: "user:example",
      params: %{
        content: "first immediate human message",
        device_id: "direct-post-device",
        client_message_id: "direct-post-1",
        submitter: %{"identity" => nil, "displayName" => "Avery"}
      }
    }

    assert %{ack: "direct-post-1"} = post.(call)
    assert {:ok, turn} = Tightbeam.Ledger.claim_next(ctx.db, "k1", "direct-post-retry")
    assert %{dedupe: "duplicate"} = post.(call)
    assert %{dedupe: "duplicate"} = post.(call)

    assert %{dedupe: "conflict"} =
             post.(put_in(call, [:params, :content], "changed direct payload"))

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM messages WHERE clientMessageId='direct-post-1'"
             )

    assert {:ok, [["user:example"]]} =
             DB.query(
               ctx.db,
               "SELECT sender FROM messages WHERE clientMessageId='direct-post-1'"
             )

    assert {:ok, [["user:example"]]} =
             DB.query(
               ctx.db,
               """
               SELECT t.origin FROM turns t JOIN messages m ON m.id=t.messageId
               WHERE m.clientMessageId='direct-post-1'
               """
             )

    assert {:ok, [[seq, "running"]]} =
             DB.query(ctx.db, "SELECT seq,status FROM turns WHERE sessionKey='k1'")

    assert seq == turn.seq
    assert turn.prompt == "[from Avery]\n\nfirst immediate human message"

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE json_extract(sourceClientIdentity,'$.clientMessageId')='direct-post-1'"
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE prompt='first immediate human message'"
             )
  end

  @tag recipient_readiness: true
  test "a busy direct prompt joins the editable source queue without opt-in", ctx do
    {:appended, current_message} =
      Tightbeam.Projection.append(ctx.db, %{
        session_key: "k1",
        role: "user",
        content: "current running turn",
        sender: "session:k1"
      })

    {:ok, current_seq} =
      Tightbeam.Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: current_message.id,
        origin: "session:k1",
        prompt: "current running turn"
      })

    assert {:ok, %{seq: ^current_seq}} =
             Tightbeam.Ledger.claim_next(ctx.db, "k1", "direct-prompt-batch-test")

    assert :queued =
             Gateway.deliver_prompt("k1", "process:tightbeam", "direct process prompt",
               db: ctx.db,
               sender: "process:tightbeam",
               conn_registry: ctx.registry,
               lane_manager: Tightbeam.LaneManager
             )

    assert {:ok, [[wake_id, "process:tightbeam", "direct process prompt", "pending"]]} =
             DB.query(
               ctx.db,
               "SELECT wakeId,origin,prompt,state FROM wakes WHERE prompt='direct process prompt'"
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE wakeId=?1 AND sourceVisibilityScope IS NOT NULL AND deliveryRule='notice-batching-v1 r2'",
               [wake_id]
             )

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [wake_id])

    assert {:ok, []} =
             DB.query(ctx.db, "SELECT seq FROM turns WHERE sessionKey='k1' AND status='queued'")
  end

  test "assignment and dispatch do not create inactivity wakes", ctx do
    handlers = Gateway.handlers(gateway_config(ctx.catalog_base, ctx.db, 0))

    owner = "test-owner"

    assert {:ok, []} =
             DB.query(ctx.db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES (?1,0,?2)", [
               owner,
               System.system_time(:millisecond)
             ])

    owner_session = ensure_main_session(ctx.db, owner)

    common = %{
      origin: "user:#{owner}",
      principal: {:user, owner},
      session_key: owner_session.session_key,
      target_role: nil,
      role_fallback: false
    }

    assert %{id: assign_id} =
             handlers["assign"].(
               Map.merge(common, %{verb: "assign", params: %{subject: "quiet assignment"}})
             )

    assert %{id: dispatch_id} =
             handlers["dispatch"].(
               Map.merge(common, %{
                 verb: "dispatch",
                 params: %{subject: "quiet dispatch", brief: "continue the assigned work"}
               })
             )

    for assignment_id <- [assign_id, dispatch_id] do
      assert %{attest: %{id: _}} =
               handlers["attest"].(%{
                 origin: "agent:#{owner_session.session_key}",
                 principal: {:session, owner_session.session_key},
                 session_key: owner_session.session_key,
                 params: %{assignment_id: assignment_id, kind: "progress"}
               })

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1 AND (consumer IN ('assignment_inactivity_deadline','assignment_inactivity_climb') OR (consumer='prompt' AND obligationRef LIKE 'assignment-inactivity-episode-v1:%'))",
                 [assignment_id]
               )
    end
  end

  @tag cold_gateway: true, gateway_cadence: true, tmp_dir: true
  test "wake scheduler keeps identity checks and omits the poll interval", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_cadence.exs",
      "guarded-gateway-cadence: ok"
    )
  end

  test "retire refuses built-in mains — the fallback target is permanent", ctx do
    Org.create(ctx.db, %{
      session_key: Org.personal_session_key("carla"),
      display_name: "Carla built-in main",
      kind: "main",
      is_built_in: true,
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: System.tmp_dir!(),
        default_harness: :claude,
        default_model: Model.new("claude-fable-5"),
        max_live_sessions_per_user: 5
      })

    assert %{code: "denied", message: message} =
             handlers["retire"].(%{
               origin: "user:carla",
               principal: {:user, "carla"},
               session_key: Org.personal_session_key("carla"),
               params: %{}
             })

    assert message =~ "permanent"
    assert Org.get(ctx.db, Org.personal_session_key("carla")).state == "active"
  end

  test "admin operator handler lists durable harness launches", ctx do
    adapter = start_supervised!({AdapterStub, self()})
    coordinator = start_supervised!({CoordinatorStub, {adapter, self()}})
    handlers = Gateway.handlers(%{db: ctx.db, adapter_coordinator: coordinator})
    call = %{origin: "user:carla", session_key: nil, params: %{}}

    assert %{harness_processes: [%{launch_id: "launch-1", state: "kill_failed"}]} =
             handlers["harness-processes"].(call)

    assert_receive :harness_processes
  end

  test "retire atomically cascades parent-last, interrupts assignments, and removes every wire",
       ctx do
    case ConnRegistry.start_link(name: Tightbeam.ConnRegistry) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {:ok, _ref, nil} =
      ConnRegistry.register(Tightbeam.ConnRegistry, %{
        pid: self(),
        user_id: "carla",
        device_id: "cascade-device",
        is_admin: false,
        subscriptions: MapSet.new(["chat"])
      })

    root = create_session(ctx.db, "cascade-root", "carla")
    child = create_session(ctx.db, "cascade-child", "carla", root.session_key)
    grandchild = create_session(ctx.db, "cascade-grandchild", "carla", child.session_key)

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO assignments (id, subject, holderKey, openedByUser, openedAt) VALUES ('asg_retire', 'work', ?1, 'carla', 1)",
        [root.session_key]
      )

    parent = self()

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        wake_tick_ms: 1_000,
        on_retired: fn key -> send(parent, {:retired, key}) end
      })

    result =
      handlers["retire"].(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: root.session_key,
        params: %{}
      })

    assert result.retired_session_keys == [
             grandchild.session_key,
             child.session_key,
             root.session_key
           ]

    assert result.deferred == []
    assert_receive {:retired, "cascade-grandchild"}
    assert_receive {:retired, "cascade-child"}
    assert_receive {:retired, "cascade-root"}

    for key <- result.retired_session_keys do
      assert Org.get(ctx.db, key).state == "retired"
      expected = Payloads.stream_deleted(key)
      assert_receive {:push, ^expected}
    end

    assert {:ok, [["closed", "revoked"]]} =
             DB.query(ctx.db, "SELECT state, outcome FROM assignments WHERE id='asg_retire'")

    assert {:ok, [["cascade-root", "interrupted-by-retire"]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey, reason FROM assignment_interruptions WHERE assignmentId='asg_retire'"
             )
  end

  test "retiring the last live session closes its harness session and shared adapter", ctx do
    ensure_global_registry()
    Org.retire(ctx.db, "k1", "test:gateway", 1_000)
    session = create_session(ctx.db, "reap-last", "carla")
    session = Org.set_identity(ctx.db, session.session_key, nil, "reap-last-identity")
    Org.append_pointer(ctx.db, session.session_key, "harness-last", "created")

    adapter =
      start_supervised!(%{
        id: {:reap_adapter, System.unique_integer([:positive])},
        start: {AdapterStub, :start_link, [self()]},
        restart: :temporary
      })

    coordinator = start_supervised!({CoordinatorStub, {adapter, self()}})
    monitor = Process.monitor(adapter)

    result =
      Gateway.handlers(%{
        db: ctx.db,
        wake_tick_ms: 1_000,
        adapter_coordinator: coordinator
      })["retire"].(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: session.session_key,
        params: %{}
      })

    assert result.retired_session_keys == [session.session_key]
    assert_receive {:close_session, "harness-last"}
    assert_receive {:close_adapter, {:claude, "shared", "testhost"}}
    assert_receive {:DOWN, ^monitor, :process, ^adapter, :normal}
  end

  test "retirement archives unregistered local files and preserves registered file and directory paths",
       ctx do
    ensure_global_registry()

    base_dir =
      Path.join(System.tmp_dir!(), "gateway_artifacts_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(base_dir) end)

    session = create_session(ctx.db, "artifact:writer", "carla")
    local_host = Placement.local_host_name()

    {:ok, _} =
      DB.query(ctx.db, "UPDATE sessions SET host = ?2 WHERE sessionKey = ?1", [
        session.session_key,
        local_host
      ])

    session = Org.get(ctx.db, session.session_key)
    workspace = Placement.workdir_path(%{base_dir: base_dir, db: ctx.db}, session)
    artifact_path = Path.join(workspace, "specs/banana.md")
    checkout_file = Path.join(workspace, "checkout/.git/HEAD")
    checkout_build = Path.join(workspace, "checkout/target/build/output.bin")
    unregistered_file = Path.join(workspace, "scratch.txt")
    File.mkdir_p!(Path.dirname(artifact_path))
    File.mkdir_p!(Path.dirname(checkout_file))
    File.mkdir_p!(Path.dirname(checkout_build))
    File.write!(artifact_path, "banana")
    File.write!(checkout_file, "ref: refs/heads/main")
    File.write!(checkout_build, "generated")
    File.write!(unregistered_file, "keep this scratch work")
    File.write!(Path.join(Path.dirname(unregistered_file), ".DS_Store"), "regenerable")

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO work_items
          (id, title, ownerUserId, createdByUser, createdAt)
        VALUES ('wi_banana', 'Banana', 'carla', 'carla', 1)
        """
      )

    for message_id <- ~w(msg_banana_artifact msg_checkout_artifact msg_external_artifact) do
      {:ok, _} =
        DB.query(
          ctx.db,
          """
          INSERT INTO messages
            (id, sessionKey, role, content, timestamp, llmVisibleMessageId)
          VALUES (?1, ?2, 'assistant', 'artifact-record', 1, ?1)
          """,
          [message_id, session.session_key]
        )
    end

    artifact =
      Artifacts.record(ctx.db, %{
        principal: {:session, session.session_key},
        session_key: session.session_key,
        recorded_message_id: "msg_banana_artifact",
        params: %{
          kind: "spec",
          title: "Banana spec",
          origin_path: artifact_path,
          work_item_id: "wi_banana"
        }
      })

    checkout_artifact =
      Artifacts.record(ctx.db, %{
        principal: {:session, session.session_key},
        session_key: session.session_key,
        recorded_message_id: "msg_checkout_artifact",
        params: %{
          kind: "data",
          title: "Checkout",
          origin_path: Path.join(workspace, "checkout"),
          work_item_id: "wi_banana"
        }
      })

    external =
      Artifacts.record(ctx.db, %{
        principal: {:session, session.session_key},
        session_key: session.session_key,
        recorded_message_id: "msg_external_artifact",
        params: %{
          kind: "report",
          title: "External report",
          origin_path: "/outside/report.md",
          work_item_id: "wi_banana"
        }
      })

    result =
      retirement_cleanup_handler(%{
        db: ctx.db,
        base_dir: base_dir,
        wake_tick_ms: 1_000,
        workspace_cleanup_runner: &Tightbeam.WorkspaceCleanup.system_runner/3
      }).(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: session.session_key,
        params: %{}
      })

    assert result.retired_session_keys == [session.session_key]
    assert [%{status: "completed"} = cleanup] = result.workspace_cleanup
    refute File.exists?(workspace)
    assert File.read!(Artifacts.get(ctx.db, artifact.artifact_id).home) == "banana"

    assert File.read!(
             Path.join(Artifacts.get(ctx.db, checkout_artifact.artifact_id).home, ".git/HEAD")
           ) == "ref: refs/heads/main"

    assert File.read!(
             Path.join(
               Artifacts.get(ctx.db, checkout_artifact.artifact_id).home,
               "target/build/output.bin"
             )
           ) == "generated"

    assert [%{archive_path: archive}] = result.retired_sessions
    assert File.read!(Path.join(archive, "scratch.txt")) == "keep this scratch work"
    refute File.exists?(Path.join(archive, ".DS_Store"))

    unchanged = Artifacts.get(ctx.db, artifact.artifact_id)
    assert unchanged.state == "archived"
    assert File.exists?(unchanged.home)

    retained_directory = Artifacts.get(ctx.db, checkout_artifact.artifact_id)
    assert retained_directory.state == "archived"
    assert retained_directory.origin_path == Path.join(workspace, "checkout")

    unchanged_external = Artifacts.get(ctx.db, external.artifact_id)
    assert unchanged_external.state == "in-workspace"
    assert unchanged_external.home == nil

    assert cleanup.removed_count > 0

    assert Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "retired_workspace_cleanup_completed" and
               event.subject == session.session_key and
               JSON.decode!(event.detail)["removed_count"] == cleanup.removed_count
           end)
  end

  test "retirement dispatches remote cleanup through the configured SSH alias", ctx do
    ensure_global_registry()
    fixture = remote_cleanup_fixture(ctx.db, "success")
    report_path = Path.join(fixture.workspace, "reports/remote.md")
    checkout_file = Path.join(fixture.workspace, "registered-checkout/.git/HEAD")
    checkout_output = Path.join(fixture.workspace, "registered-checkout/target/build.bin")
    unregistered_file = Path.join(fixture.workspace, "scratch.txt")
    File.mkdir_p!(Path.dirname(report_path))
    File.mkdir_p!(Path.dirname(checkout_file))
    File.mkdir_p!(Path.dirname(checkout_output))
    File.write!(report_path, "remote report")
    File.write!(checkout_file, "ref: refs/heads/main")
    File.write!(checkout_output, "preserve the registered directory subtree")
    File.write!(unregistered_file, "keep this scratch work")
    File.write!(Path.join(Path.dirname(unregistered_file), ".DS_Store"), "regenerable")

    report = remote_artifact(ctx.db, fixture, "report", "reports/remote.md")
    checkout = remote_artifact(ctx.db, fixture, "checkout", "registered-checkout")

    parent = self()

    fake_ssh = fn invocation, script, input ->
      send(parent, {:remote_cleanup_invocation, invocation})
      Tightbeam.WorkspaceCleanup.system_runner(["sh", "-c", script], script, input)
    end

    result =
      retirement_cleanup_handler(%{
        db: ctx.db,
        base_dir: fixture.base_dir,
        wake_tick_ms: 1_000,
        workspace_cleanup_runner: fake_ssh
      }).(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: fixture.session.session_key,
        params: %{}
      })

    assert result.retired_session_keys == [fixture.session.session_key]
    assert [%{status: "completed"} = cleanup] = result.workspace_cleanup
    assert_receive {:remote_cleanup_invocation, invocation}
    assert Enum.take(invocation, 1) == ["ssh"]
    assert "retire-success" in invocation
    assert "ServerAliveInterval=5" in invocation
    assert "ServerAliveCountMax=2" in invocation
    assert File.read!(Artifacts.get(ctx.db, report.artifact_id).home) == "remote report"

    assert File.read!(Path.join(Artifacts.get(ctx.db, checkout.artifact_id).home, ".git/HEAD")) ==
             "ref: refs/heads/main"

    assert File.read!(
             Path.join(Artifacts.get(ctx.db, checkout.artifact_id).home, "target/build.bin")
           ) == "preserve the registered directory subtree"

    assert [%{archive_path: archive}] = result.retired_sessions
    assert File.read!(Path.join(archive, "scratch.txt")) == "keep this scratch work"
    refute File.exists?(Path.join(archive, ".DS_Store"))
    assert Artifacts.get(ctx.db, report.artifact_id).state == "archived"
    assert Artifacts.get(ctx.db, checkout.artifact_id).state == "archived"
    assert cleanup.removed_count > 0

    assert Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "retired_workspace_cleanup_completed" and
               event.subject == fixture.session.session_key
           end)
  end

  test "remote cleanup reports SSH failure without claiming removal", ctx do
    ensure_global_registry()
    fixture = remote_cleanup_fixture(ctx.db, "failure")
    retained_path = Path.join(fixture.workspace, "reports/remote.md")
    File.mkdir_p!(Path.dirname(retained_path))
    File.write!(retained_path, "retained after failed dispatch")
    artifact = remote_artifact(ctx.db, fixture, "report", "reports/remote.md")
    parent = self()

    result =
      retirement_cleanup_handler(%{
        db: ctx.db,
        base_dir: fixture.base_dir,
        wake_tick_ms: 1_000,
        workspace_cleanup_runner: fn invocation, _script, _input ->
          send(parent, {:remote_cleanup_invocation, invocation})
          {"connection refused", 255}
        end
      }).(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: fixture.session.session_key,
        params: %{}
      })

    assert [
             %{
               status: "incomplete",
               removed_count: 0,
               removed_count_complete: false,
               result_confirmed: false,
               command_exit: 255
             } = cleanup
           ] = result.workspace_cleanup

    assert_receive {:remote_cleanup_invocation, invocation}
    assert "retire-failure" in invocation
    assert File.read!(retained_path) == "retained after failed dispatch"
    assert Artifacts.get(ctx.db, artifact.artifact_id).state == "in-workspace"

    assert Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "retired_workspace_cleanup_incomplete" and
               event.subject == fixture.session.session_key and
               "cleanup_command_failed" in JSON.decode!(event.detail)["blockers"]
           end)
  end

  test "a hung cleanup runner times out outside the database owner", ctx do
    ensure_global_registry()
    fixture = remote_cleanup_fixture(ctx.db, "timeout")
    scratch = Path.join(fixture.workspace, "scratch.txt")
    File.write!(scratch, "keep until the runner confirms cleanup")
    parent = self()

    handler =
      retirement_cleanup_handler(%{
        db: ctx.db,
        base_dir: fixture.base_dir,
        wake_tick_ms: 1_000,
        workspace_cleanup_timeout_ms: 2_000,
        workspace_cleanup_runner: fn invocation, _script, _input ->
          send(parent, {:cleanup_runner_started, invocation})

          receive do
            :never -> {"", 0}
          end
        end
      })

    retirement =
      Task.async(fn ->
        handler.(%{
          origin: "user:carla",
          principal: {:user, "carla"},
          session_key: fixture.session.session_key,
          params: %{}
        })
      end)

    assert_receive {:cleanup_runner_started, invocation}, 1_000
    assert "retire-timeout" in invocation

    database_read = Task.async(fn -> DB.query(ctx.db, "SELECT 1") end)
    database_result = Task.yield(database_read, 500)
    if is_nil(database_result), do: Task.shutdown(database_read, :brutal_kill)
    assert {:ok, {:ok, [[1]]}} = database_result

    rejected_late_artifact = remote_artifact(ctx.db, fixture, "late", "reports/late.md")
    assert rejected_late_artifact.code == "session_not_active"

    result = Task.await(retirement, 3_000)

    assert [
             %{status: "incomplete", removed_count_complete: false, result_confirmed: false} =
               cleanup
           ] =
             result.workspace_cleanup

    assert Enum.any?(cleanup.blockers, &(&1.reason == "cleanup_runner_timeout"))
    assert File.read!(scratch) == "keep until the runner confirms cleanup"
  end

  test "cleanup fails closed when an artifact path resolves with different spelling", ctx do
    ensure_global_registry()
    fixture = remote_cleanup_fixture(ctx.db, "path-spelling")
    differently_spelled_path = Path.join(fixture.workspace, "reports/report.md")
    registered_path = "reports/Report.md"
    File.mkdir_p!(Path.dirname(differently_spelled_path))
    File.write!(differently_spelled_path, "registered path must not be removed")
    remote_artifact(ctx.db, fixture, "path-spelling", registered_path)

    result =
      retirement_cleanup_handler(%{
        db: ctx.db,
        base_dir: fixture.base_dir,
        wake_tick_ms: 1_000,
        workspace_cleanup_runner: fn _invocation, script, input ->
          Tightbeam.WorkspaceCleanup.system_runner(["sh", "-c", script], script, input)
        end
      }).(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: fixture.session.session_key,
        params: %{}
      })

    assert [cleanup] = result.workspace_cleanup

    if File.exists?(Path.join(fixture.workspace, registered_path)) do
      assert File.read!(differently_spelled_path) == "registered path must not be removed"
      assert Enum.any?(cleanup.blockers, &(&1.reason == "artifact_path_spelling_mismatch"))
    else
      refute File.exists?(differently_spelled_path)
      assert Enum.any?(cleanup.blockers, &(&1.reason == "artifact_missing"))
    end
  end

  test "replaying retirement retries incomplete cleanup and preserves registered artifacts",
       ctx do
    ensure_global_registry()
    fixture = remote_cleanup_fixture(ctx.db, "retry")
    protected_path = Path.join(fixture.workspace, "z-protected/keep.md")
    first_removed = Path.join(fixture.workspace, "a/.cache/first")
    injected_failure = Path.join(fixture.workspace, "z/.cache/z-failure.txt")
    scratch = Path.join(fixture.workspace, "scratch.txt")
    outside = Path.join(fixture.base_dir, "outside/keep.md")
    File.mkdir_p!(Path.dirname(protected_path))
    File.mkdir_p!(Path.dirname(outside))
    File.write!(protected_path, "registered content")
    File.mkdir_p!(Path.dirname(first_removed))
    File.mkdir_p!(Path.dirname(injected_failure))
    File.write!(scratch, "preserve through retry")
    File.write!(first_removed, "removed during the partial attempt")
    File.write!(injected_failure, "removed on retry")
    File.write!(outside, "must remain outside the root")
    artifact = remote_artifact(ctx.db, fixture, "retry", "z-protected/keep.md")
    attempts = :atomics.new(1, [])

    fake_ssh = fn invocation, script, input ->
      case :atomics.add_get(attempts, 1, 1) do
        1 ->
          fail_one_entry = """
          rm() {
            case "$*" in
              *z-failure.txt*) return 1 ;;
              *) command rm "$@" ;;
            esac
          }
          """

          Tightbeam.WorkspaceCleanup.system_runner(
            ["sh", "-c", fail_one_entry <> script],
            script,
            input
          )

        _ ->
          assert "retire-retry" in invocation
          Tightbeam.WorkspaceCleanup.system_runner(["sh", "-c", script], script, input)
      end
    end

    handler =
      retirement_cleanup_handler(%{
        db: ctx.db,
        base_dir: fixture.base_dir,
        wake_tick_ms: 1_000,
        workspace_cleanup_runner: fake_ssh
      })

    call = %{
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: fixture.session.session_key,
      params: %{idempotency_key: "retry-cleanup-session"}
    }

    first = handler.(call)
    assert [%{status: "incomplete"} = partial] = first.workspace_cleanup
    assert partial.removed_count > 0
    refute File.exists?(first_removed)
    assert File.exists?(injected_failure)
    assert File.read!(scratch) == "preserve through retry"
    assert File.read!(protected_path) == "registered content"

    retry = handler.(call)
    assert retry.retired_session_keys == [fixture.session.session_key]
    assert [%{status: "completed"} = completed] = retry.workspace_cleanup
    refute File.exists?(fixture.workspace)
    artifact_home = Artifacts.get(ctx.db, artifact.artifact_id).home
    assert File.read!(artifact_home) == "registered content"
    archive = Path.dirname(Path.dirname(artifact_home))
    assert File.read!(Path.join(archive, "scratch.txt")) == "preserve through retry"
    assert [%{archive_path: ^archive}] = retry.retired_sessions
    refute File.exists?(Path.join(archive, "z/.cache"))
    refute File.exists?(injected_failure)
    assert File.read!(outside) == "must remain outside the root"
    assert Artifacts.get(ctx.db, artifact.artifact_id).state == "archived"
    assert 2 == :atomics.get(attempts, 1)

    cleanup_events =
      EventLog.lifecycle_events(ctx.db)
      |> Enum.filter(&(&1.subject == fixture.session.session_key))
      |> Enum.filter(
        &(&1.kind in [
            "retired_workspace_cleanup_completed",
            "retired_workspace_cleanup_incomplete"
          ])
      )

    assert Enum.map(cleanup_events, & &1.kind) == [
             "retired_workspace_cleanup_incomplete",
             "retired_workspace_cleanup_completed"
           ]

    assert completed.removed_count > 0
  end

  test "remote cleanup ignores legacy artifacts with no location", ctx do
    ensure_global_registry()
    fixture = remote_cleanup_fixture(ctx.db, "legacy")
    artifact_path = Path.join(fixture.workspace, "reports/legacy.md")
    File.mkdir_p!(Path.dirname(artifact_path))
    File.write!(artifact_path, "legacy artifact")
    artifact = remote_artifact(ctx.db, fixture, "legacy", "reports/legacy.md")

    :ok = DB.execute(ctx.db, "DROP TRIGGER artifacts_origin_immutable")

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE artifacts SET originHost=NULL, originWorkspace=NULL WHERE artifactId=?1",
        [artifact.artifact_id]
      )

    parent = self()

    result =
      retirement_cleanup_handler(%{
        db: ctx.db,
        base_dir: fixture.base_dir,
        wake_tick_ms: 1_000,
        workspace_cleanup_runner: fn invocation, script, input ->
          send(parent, {:unexpected_remote_cleanup, invocation})
          Tightbeam.WorkspaceCleanup.system_runner(["sh", "-c", script], script, input)
        end
      }).(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: fixture.session.session_key,
        params: %{}
      })

    assert [%{status: "completed"}] = result.workspace_cleanup
    refute File.exists?(fixture.workspace)
    assert Artifacts.get(ctx.db, artifact.artifact_id).state == "in-workspace"
    assert_receive {:unexpected_remote_cleanup, _invocation}
  end

  test "remote cleanup preflight fails closed when a protected route changes to a symlink", ctx do
    ensure_global_registry()
    fixture = remote_cleanup_fixture(ctx.db, "race")
    protected_file = Path.join(fixture.workspace, "z-protected/keep.md")
    outside = Path.join(fixture.base_dir, "outside")
    scratch = Path.join(fixture.workspace, "a-scratch.txt")
    File.mkdir_p!(Path.dirname(protected_file))
    File.mkdir_p!(outside)
    File.write!(protected_file, "registered before the race")
    File.write!(Path.join(outside, "keep.md"), "outside the workdir")
    File.write!(scratch, "preserve when preflight detects the raced route")
    artifact = remote_artifact(ctx.db, fixture, "protected", "z-protected/keep.md")
    parent = self()

    result =
      retirement_cleanup_handler(%{
        db: ctx.db,
        base_dir: fixture.base_dir,
        wake_tick_ms: 1_000,
        workspace_cleanup_runner: fn invocation, script, input ->
          send(parent, {:remote_cleanup_invocation, invocation})
          File.rm_rf!(Path.join(fixture.workspace, "z-protected"))
          File.ln_s!(outside, Path.join(fixture.workspace, "z-protected"))
          Tightbeam.WorkspaceCleanup.system_runner(["sh", "-c", script], script, input)
        end
      }).(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: fixture.session.session_key,
        params: %{}
      })

    assert [%{status: "incomplete", blockers: blockers} = cleanup] = result.workspace_cleanup
    assert_receive {:remote_cleanup_invocation, invocation}
    assert "retire-race" in invocation
    assert Enum.any?(blockers, &(&1.reason == "symlink_route"))
    assert File.lstat!(Path.join(fixture.workspace, "z-protected")).type == :symlink
    assert File.read!(Path.join(outside, "keep.md")) == "outside the workdir"
    assert Artifacts.get(ctx.db, artifact.artifact_id).state == "in-workspace"
    assert cleanup.removed_count == 0
    assert File.read!(scratch) == "preserve when preflight detects the raced route"
  end

  test "retiring with a live adapter sibling leaves the adapter up and records residency", ctx do
    ensure_global_registry()
    retired = create_session(ctx.db, "reap-sibling-retired", "carla")
    retired = Org.set_identity(ctx.db, retired.session_key, nil, "reap-sibling-identity")
    sibling = create_session(ctx.db, "reap-sibling-live", "carla")
    _sibling = Org.set_identity(ctx.db, sibling.session_key, nil, "reap-sibling-identity")
    Org.append_pointer(ctx.db, retired.session_key, "harness-retired", "created")

    adapter =
      start_supervised!(%{
        id: {:reap_adapter, System.unique_integer([:positive])},
        start: {AdapterStub, :start_link, [self()]},
        restart: :temporary
      })

    coordinator = start_supervised!({CoordinatorStub, {adapter, self()}})

    result =
      Gateway.handlers(%{
        db: ctx.db,
        wake_tick_ms: 1_000,
        adapter_coordinator: coordinator
      })["retire"].(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: retired.session_key,
        params: %{}
      })

    assert result.retired_session_keys == [retired.session_key]
    assert_receive {:close_session, "harness-retired"}
    refute_receive {:close_adapter, _key}
    assert Process.alive?(adapter)

    assert Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "harness_context_resident" and
               event.subject == retired.session_key and
               event.detail == "harness context resident until adapter recycle"
           end)
  end

  test "a harness session close error cannot fail the committed retire", ctx do
    ensure_global_registry()
    Org.retire(ctx.db, "k1", "test:gateway", 1_000)
    session = create_session(ctx.db, "reap-close-error", "carla")
    session = Org.set_identity(ctx.db, session.session_key, nil, "reap-error-identity")
    Org.append_pointer(ctx.db, session.session_key, "harness-close-error", "created")

    adapter =
      start_supervised!(%{
        id: {:reap_error_adapter, System.unique_integer([:positive])},
        start: {CloseErrorAdapterStub, :start_link, [self()]},
        restart: :temporary
      })

    coordinator = start_supervised!({CoordinatorStub, {adapter, self()}})

    result =
      Gateway.handlers(%{
        db: ctx.db,
        wake_tick_ms: 1_000,
        adapter_coordinator: coordinator
      })["retire"].(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: session.session_key,
        params: %{}
      })

    assert result.retired_session_keys == [session.session_key]
    assert Org.get(ctx.db, session.session_key).state == "retired"
    assert_receive {:close_session_failed, "harness-close-error"}
    assert_receive {:close_adapter, {:claude, "shared", "testhost"}}
  end

  test "critical lease renewal is hard-capped and defers the entire cascade idempotently", ctx do
    ensure_main_session(ctx.db, "carla")
    root = create_session(ctx.db, "leased-root", "carla")
    child = create_session(ctx.db, "leased-child", "carla", root.session_key)

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        wake_tick_ms: 1_000,
        critical_lease_hard_cap_ms: 2_000
      })

    first =
      handlers["critical"].(%{
        principal: {:session, child.session_key},
        params: %{for_ms: 1_500, reason: "main commit"}
      })

    renewed =
      handlers["critical"].(%{
        principal: {:session, child.session_key},
        params: %{for_ms: 1_500, reason: "finish commit"}
      })

    assert renewed.hard_deadline == first.hard_deadline
    assert renewed.expires_at == first.hard_deadline

    call = %{
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: root.session_key,
      params: %{}
    }

    deferred = handlers["retire"].(call)

    assert deferred.retired_session_keys == []
    assert Enum.map(deferred.deferred, & &1.session_key) == [child.session_key, root.session_key]
    assert Org.get(ctx.db, root.session_key).state == "active"
    assert Org.get(ctx.db, child.session_key).state == "active"
    assert pending = Wakes.list_pending(ctx.db)
    assert length(pending) == 2
    wake = Enum.find(pending, &(&1.session_key == child.session_key))
    assert wake.due_at == first.hard_deadline
    assert wake.prompt =~ "was deferred"
    assert wake.prompt =~ "will be woken to retry"
    refute wake.prompt =~ "retirement is deferred only until"

    again = handlers["retire"].(call)
    assert again.deferred == deferred.deferred
    assert length(Wakes.list_pending(ctx.db)) == 2
    same_wake = Enum.find(Wakes.list_pending(ctx.db), &(&1.session_key == child.session_key))
    assert same_wake.wake_id == wake.wake_id
    refute again.unfinished_retirement.id == deferred.unfinished_retirement.id
  end

  @tag cold_gateway: true, tmp_dir: true
  test "children preserves the cli token while refreshing the gateway port", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_token.exs",
      "guarded-gateway-token: ok"
    )
  end

  @tag cold_gateway: true, tmp_dir: true
  test "children writes the instance's ACTUAL RELEASE_NODE and owned pid into the descriptor, fresh every boot",
       %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_descriptor.exs",
      "guarded-gateway-descriptor: ok"
    )
  end

  @tag cold_gateway: true, tmp_dir: true
  test "the persisted developer node does not enable distribution on the packaged gateway",
       %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_descriptor.exs",
      "guarded-gateway-descriptor: ok"
    )
  end

  @tag cold_gateway: true, tmp_dir: true
  test "gateway startup drains pending legacy inactivity wakes", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "legacy_assignment_inactivity_startup.exs",
      "legacy-assignment-inactivity-startup: ok"
    )
  end

  test "assignment operations and retirement need no inactivity policy", ctx do
    config = gateway_config(ctx.catalog_base, ctx.db, 0)
    handlers = Gateway.handlers(config)
    assert [] = Rules.load!(ctx.catalog_base, Map.keys(handlers))
    assert is_nil(Rules.reaction_policy("assignment-inactivity"))

    owner = "test-owner"

    assert {:ok, []} =
             DB.query(ctx.db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES (?1,0,?2)", [
               owner,
               System.system_time(:millisecond)
             ])

    owner_session = ensure_main_session(ctx.db, owner)

    common = %{
      origin: "user:#{owner}",
      principal: {:user, owner},
      session_key: owner_session.session_key,
      target_role: nil,
      role_fallback: false
    }

    assert %{id: assignment_id} =
             handlers["assign"].(
               Map.merge(common, %{
                 verb: "assign",
                 params: %{subject: "assignment without inactivity policy"}
               })
             )

    assert %{id: dispatch_id} =
             handlers["dispatch"].(
               Map.merge(common, %{
                 verb: "dispatch",
                 params: %{subject: "dispatch without inactivity policy", brief: "continue work"}
               })
             )

    for assignment_id <- [assignment_id, dispatch_id] do
      assert %{attest: %{id: _}} =
               handlers["attest"].(%{
                 origin: "agent:#{owner_session.session_key}",
                 principal: {:session, owner_session.session_key},
                 session_key: owner_session.session_key,
                 params: %{assignment_id: assignment_id, kind: "progress"}
               })
    end

    assert %{state: "closed"} =
             handlers["revoke-assignment"].(%{
               origin: "agent:#{owner_session.session_key}",
               principal: {:session, owner_session.session_key},
               session_key: owner_session.session_key,
               params: %{assignment_id: assignment_id, reason: "reopen after progress"}
             })

    assert %{state: "open"} =
             handlers["reopen-assignment"].(%{
               origin: "agent:#{owner_session.session_key}",
               principal: {:session, owner_session.session_key},
               session_key: owner_session.session_key,
               params: %{assignment_id: assignment_id, reason: "continue work"}
             })

    retiree = create_session(ctx.db, "no-inactivity-retiree", owner)

    assert %{id: _} =
             handlers["assign"].(
               Map.merge(common, %{
                 session_key: retiree.session_key,
                 verb: "assign",
                 params: %{subject: "assignment closed on retirement"}
               })
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE assignmentId IN (?1,?2) AND consumer IN ('assignment_inactivity_deadline','assignment_inactivity_climb')",
               [assignment_id, dispatch_id]
             )

    assert %{retired_session_keys: [retired_key]} =
             handlers["retire"].(%{
               origin: "user:#{owner}",
               principal: {:user, owner},
               session_key: retiree.session_key,
               params: %{}
             })

    assert retired_key == retiree.session_key
    assert Org.get(ctx.db, retiree.session_key).state == "retired"
  end

  @tag cold_gateway: true, gateway_retired: true, tmp_dir: true
  test "children installs row recognition before recovery closes retired assignments", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_retired.exs",
      "guarded-gateway-retired: ok"
    )
  end

  test "repair-assignment requires outcome reconciliation and appends one deduped rerun", ctx do
    session = Org.get(ctx.db, "k1")

    assert {:ok, []} =
             DB.transaction(ctx.db, fn txn ->
               DB.Txn.q(
                 txn,
                 """
                 INSERT INTO assignments
                   (id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider)
                 VALUES ('asg_runner_repair','continue work','k1','carla',1,'open',?1,?2)
                 """,
                 [session.harness, session.provider]
               )
             end)

    {:ok, source_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m-runner-repair",
        origin: "agent:k1",
        prompt: "continue work",
        assignment_id: "asg_runner_repair"
      })

    {:ok, claimed_turn} = Ledger.claim_next(ctx.db, "k1", "test-lane")

    :ok =
      Ledger.finish(ctx.db, source_seq, "failed_unknown", "interrupted: outcome unknown",
        owner_lease: claimed_turn.owner_lease
      )

    assert {:opened, incident} =
             HarnessHealth.observe(ctx.db, %{
               correlation_id: "gateway-repair-interrupted",
               harness: session.harness,
               host: session.host,
               failure_class: "interrupted-outcome-unknown",
               evidence_kind: "authoritative-provider",
               session_key: "k1",
               assignment_id: "asg_runner_repair",
               observed_at: 10,
               cause: "restart interrupted turn",
               principal: "process:tightbeam"
             })

    lane = :"repair_lane_#{System.unique_integer([:positive])}"
    {:ok, lane_pid} = LaneDoorbell.start_link({self(), lane})
    on_exit(fn -> if Process.alive?(lane_pid), do: GenServer.stop(lane_pid) end)
    handler = Gateway.handlers(gateway_config(ctx.catalog_base, ctx.db, 0))["repair-assignment"]

    call = %{
      origin: "user:carla",
      principal: {:user, "carla"},
      lane_manager: lane,
      params: %{
        assignment_id: "asg_runner_repair",
        action: "rerun",
        idempotency_key: "repair-one"
      }
    }

    assert %{ok: false, code: "outcome_reconciliation_required"} =
             handler.(put_in(call, [:params, :idempotency_key], "repair-unreconciled"))

    repaired = handler.(put_in(call, [:params, :outcome], "not-completed"))
    assert repaired.ok
    assert repaired.incidentId == incident.id
    assert repaired.sourceTurnSeq == source_seq
    assert_receive {:ensure_lane, "k1"}

    duplicate = handler.(put_in(call, [:params, :outcome], "not-completed"))
    assert duplicate == repaired
    refute_receive {:ensure_lane, "k1"}, 50

    assert {:ok, [["open"]]} =
             DB.query(ctx.db, "SELECT state FROM assignments WHERE id='asg_runner_repair'")

    assert {:ok, [[^source_seq, "failed_unknown"], [attempt_seq, "queued"]]} =
             DB.query(
               ctx.db,
               "SELECT seq,status FROM turns WHERE assignmentId='asg_runner_repair' ORDER BY seq"
             )

    assert attempt_seq == repaired.attemptTurnSeq
  end

  test "a repair other than the incident's recommendation runs and states the difference",
       ctx do
    session = Org.get(ctx.db, "k1")

    assert {:ok, []} =
             DB.transaction(ctx.db, fn txn ->
               DB.Txn.q(
                 txn,
                 """
                 INSERT INTO assignments
                   (id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider)
                 VALUES ('asg_other_repair','continue work','k1','carla',1,'open',?1,?2)
                 """,
                 [session.harness, session.provider]
               )
             end)

    {:ok, source_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m-other-repair",
        origin: "agent:k1",
        prompt: "continue work",
        assignment_id: "asg_other_repair"
      })

    {:ok, claimed_turn} = Ledger.claim_next(ctx.db, "k1", "test-lane")

    :ok =
      Ledger.finish(ctx.db, source_seq, "failed", "task crashed",
        owner_lease: claimed_turn.owner_lease
      )

    assert {:opened, incident} =
             HarnessHealth.observe(ctx.db, %{
               correlation_id: "gateway-repair-task-crash",
               harness: session.harness,
               host: session.host,
               failure_class: "task_crash",
               evidence_kind: "authoritative-provider",
               session_key: "k1",
               assignment_id: "asg_other_repair",
               observed_at: 10,
               cause: "adapter task crashed",
               principal: "process:tightbeam"
             })

    assert HarnessHealth.get(ctx.db, incident.id).repair.action == "restart"

    lane = :"other_repair_lane_#{System.unique_integer([:positive])}"
    {:ok, lane_pid} = LaneDoorbell.start_link({self(), lane})
    on_exit(fn -> if Process.alive?(lane_pid), do: GenServer.stop(lane_pid) end)
    handler = Gateway.handlers(gateway_config(ctx.catalog_base, ctx.db, 0))["repair-assignment"]

    call = %{
      origin: "user:carla",
      principal: {:user, "carla"},
      lane_manager: lane,
      params: %{
        assignment_id: "asg_other_repair",
        action: "rerun",
        outcome: "not-completed",
        idempotency_key: "other-repair-one"
      }
    }

    line =
      "FYI: incident #{incident.id} recommends restart; this repair requests rerun; " <>
        "decide for yourself whether that is acceptable"

    repaired = handler.(call)
    assert %{ok: true, action: "rerun", fyi: [^line]} = repaired
    assert repaired.incidentId == incident.id
    assert repaired.sourceTurnSeq == source_seq
    assert_receive {:ensure_lane, "k1"}

    # The recorded repair outcome carries the FYI on replay.
    assert handler.(call) == repaired

    assert {:ok, [[^source_seq, "failed"], [attempt_seq, "queued"]]} =
             DB.query(
               ctx.db,
               "SELECT seq,status FROM turns WHERE assignmentId='asg_other_repair' ORDER BY seq"
             )

    assert attempt_seq == repaired.attemptTurnSeq

    # The rerun's own outcome check still refuses an unreconciled outcome.
    assert %{ok: false, code: "outcome_reconciliation_required"} =
             unreconciled =
             handler.(
               call
               |> put_in([:params, :idempotency_key], "other-repair-unreconciled")
               |> update_in([:params], &Map.delete(&1, :outcome))
             )

    refute Map.has_key?(unreconciled, :fyi)
  end

  test "an opener can relaunch a never-launched holder without revoking custody", ctx do
    session = Org.get(ctx.db, "k1")

    {:appended, current_message} =
      Tightbeam.Projection.append(ctx.db, %{
        session_key: "k1",
        role: "user",
        content: "current holder turn",
        sender: "session:k1"
      })

    {:ok, current_seq} =
      Tightbeam.Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: current_message.id,
        origin: "session:k1",
        prompt: "current holder turn"
      })

    assert {:ok, %{seq: ^current_seq}} =
             Tightbeam.Ledger.claim_next(ctx.db, "k1", "relaunch-busy-test")

    assert {:ok, []} =
             DB.transaction(ctx.db, fn txn ->
               DB.Txn.q(
                 txn,
                 """
                 INSERT INTO assignments
                   (id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider)
                 VALUES ('asg_never_launched','start the work','k1','carla',2,'open',?1,?2)
                 """,
                 [session.harness, session.provider]
               )
             end)

    lane = :"relaunch_lane_#{System.unique_integer([:positive])}"
    {:ok, lane_pid} = LaneDoorbell.start_link({self(), lane})
    on_exit(fn -> if Process.alive?(lane_pid), do: GenServer.stop(lane_pid) end)
    handler = Gateway.handlers(gateway_config(ctx.catalog_base, ctx.db, 0))["repair-assignment"]

    call = %{
      origin: "user:carla",
      principal: {:user, "carla"},
      conn_registry: ctx.registry,
      lane_manager: lane,
      params: %{
        assignment_id: "asg_never_launched",
        action: "relaunch",
        idempotency_key: "launch-one"
      }
    }

    assert %{ok: true, action: "relaunch"} = launched = handler.(call)
    retry = put_in(call, [:params, :idempotency_key], "launch-two")
    assert %{ok: true, action: "relaunch"} = handler.(retry)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE wakeId='repair-relaunch:asg_never_launched' AND state='pending'"
             )

    refute_receive {:ensure_lane, "k1"}, 50

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "SELECT seq FROM turns WHERE assignmentId='asg_never_launched'"
             )

    assert {:ok, [["open"]]} =
             DB.query(ctx.db, "SELECT state FROM assignments WHERE id='asg_never_launched'")

    assert {:ok, [[2]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM assignment_repair_attempts WHERE assignmentId='asg_never_launched'"
             )
  end

  test "restart by a caller other than the opener executes once per key and replays its result",
       ctx do
    repair = failed_repair_route!(ctx, "asg_restart_repair", "adapter_unavailable", 30)
    {:ok, coordinator} = RepairCoordinatorStub.start_link({self(), :ok})

    handler =
      ctx.catalog_base
      |> gateway_config(ctx.db, 0)
      |> Map.put(:adapter_coordinator, coordinator)
      |> Gateway.handlers()
      |> Map.fetch!("repair-assignment")

    # zoe neither opened the assignment nor administers the organization.
    call = %{
      origin: "user:zoe",
      principal: {:user, "zoe"},
      lane_manager: ctx.lane,
      params: %{
        assignment_id: repair.assignment_id,
        action: "restart",
        idempotency_key: "restart-once"
      }
    }

    assert %{ok: true, action: "restart"} = first = handler.(call)
    assert handler.(call) == first
    assert_receive {:repair_close_adapter, {:claude, "shared", "testhost"}}
    refute_receive {:repair_close_adapter, _}, 50
    assert_receive {:ensure_lane, "k1"}
    refute_receive {:ensure_lane, "k1"}, 50

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM assignment_repair_attempts WHERE assignmentId=?1",
               [repair.assignment_id]
             )

    assert {:ok, [["open"]]} =
             DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [
               repair.assignment_id
             ])
  end

  test "a failed restart is persisted and replay never repeats the failing side effect", ctx do
    repair = failed_repair_route!(ctx, "asg_failed_restart", "task_crash", 40)
    {:ok, coordinator} = RepairCoordinatorStub.start_link({self(), {:error, :still_wedged}})

    handler =
      ctx.catalog_base
      |> gateway_config(ctx.db, 0)
      |> Map.put(:adapter_coordinator, coordinator)
      |> Gateway.handlers()
      |> Map.fetch!("repair-assignment")

    call = %{
      origin: "user:carla",
      principal: {:user, "carla"},
      params: %{
        assignment_id: repair.assignment_id,
        action: "restart",
        idempotency_key: "failed-restart-once"
      }
    }

    assert %{ok: false, code: "repair_failed"} = first = handler.(call)
    assert handler.(call) == first

    # The coordinator's own reason rides beside the unchanged message, and the
    # replay returns it too.
    assert first.message == ":still_wedged"

    assert %{
             "kind" => "term",
             "operation" => "close_adapter",
             "phase" => "repair_restart",
             "reason" => %{"$type" => "atom", "value" => "still_wedged"}
           } = first.diagnostic

    assert_receive {:repair_close_adapter, {:claude, "shared", "testhost"}}
    refute_receive {:repair_close_adapter, _}, 50

    assert HarnessHealth.get(ctx.db, repair.incident.id).state == "open"

    assert {:ok, [["open"]]} =
             DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [
               repair.assignment_id
             ])

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM turn_repair_attempts WHERE assignmentId=?1",
               [repair.assignment_id]
             )
  end

  test "model repair tunes once and exact replay returns the original rerun result", ctx do
    base_dir = role_test_base("failed-model-repair")
    Archetypes.load!(base_dir)
    local_host = Placement.local_host_name()
    Org.set_host(ctx.db, "k1", local_host)
    repair = failed_repair_route!(ctx, "asg_model_repair", "model_unavailable", 50)
    handler = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["repair-assignment"]

    Org.append_pointer(ctx.db, "k1", "existing-session", "created")
    adapter = start_supervised!({TuneAdapterStub, {self(), resident: true}})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    put_host_catalog(local_host, "claude", ["claude-sonnet-4-6"])

    start_supervised!(
      {SessionLane,
       session_key: "k1",
       db: ctx.db,
       task_sup: Tightbeam.TurnTaskSupervisor,
       runner: fn _turn -> {:ok, %{text: "incident notice delivered"}} end}
    )

    assert eventually(fn ->
             SessionLane.at_turn_boundary("k1", fn -> :ready end) == {:ok, :ready}
           end)

    call = %{
      origin: "user:carla",
      principal: {:user, "carla"},
      lane_manager: ctx.lane,
      params: %{
        assignment_id: repair.assignment_id,
        action: "tune",
        idempotency_key: "model-tune-once",
        model: "claude-sonnet-4-6"
      }
    }

    assert %{ok: true, action: "tune"} = first = handler.(call)
    assert handler.(call) == first
    assert Org.get(ctx.db, "k1").model.family == "claude-sonnet-4-6"
    assert_receive {:ensure_lane, "k1"}
    refute_receive {:ensure_lane, "k1"}, 50

    retune_markers =
      Projection.list_after(ctx.db, "k1", nil, 50, 0)
      |> Enum.filter(&String.contains?(&1.content || "", "[model retune]"))

    assert length(retune_markers) == 1
  end

  test "rate limit opens a durable no-claim park and explicit resume releases it once", ctx do
    repair = failed_repair_route!(ctx, "asg_rate_resume", "rate-limit-dead", 60)
    adapter_key = {:claude, "shared", "testhost"}
    assert Tightbeam.HarnessProcess.parked?(ctx.db, adapter_key)

    {:ok, blocked_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m-rate-blocked",
        origin: "agent:k1",
        prompt: "must remain parked",
        assignment_id: repair.assignment_id
      })

    parent = self()

    start_supervised!(
      {SessionLane,
       session_key: "k1",
       db: ctx.db,
       task_sup: Tightbeam.TurnTaskSupervisor,
       runner: fn turn ->
         send(parent, {:rate_runner, turn.seq})
         {:ok, %{text: "recovered"}}
       end}
    )

    refute_receive {:rate_runner, _}, 100

    assert {:ok, [["queued"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [blocked_seq])

    adapter_sup = :"rate_limit_adapter_sup_#{System.unique_integer([:positive])}"
    coordinator = :"rate_limit_coordinator_#{System.unique_integer([:positive])}"

    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: adapter_sup})

    start_supervised!(
      {Tightbeam.AdapterCoordinator,
       adapter_sup: adapter_sup,
       adapter_context: fn _ -> [] end,
       adapter_opts: fn _, _ -> flunk("parked work must not launch an adapter") end,
       db: ctx.db,
       name: coordinator}
    )

    assert Tightbeam.HarnessProcess.parked?(ctx.db, adapter_key)
    assert :ok = SessionLane.nudge("k1")
    refute_receive {:rate_runner, _}, 100

    assert {:ok, [["queued"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [blocked_seq])

    {:ok, repair_coordinator} = RepairCoordinatorStub.start_link({self(), :ok})

    handler =
      ctx.catalog_base
      |> gateway_config(ctx.db, 0)
      |> Map.put(:adapter_coordinator, repair_coordinator)
      |> Gateway.handlers()
      |> Map.fetch!("repair-assignment")

    call = %{
      origin: "user:carla",
      principal: {:user, "carla"},
      lane_manager: ctx.lane,
      params: %{
        assignment_id: repair.assignment_id,
        action: "resume",
        idempotency_key: "rate-resume-once"
      }
    }

    assert %{ok: true, action: "resume"} = first = handler.(call)
    assert handler.(call) == first
    refute Tightbeam.HarnessProcess.parked?(ctx.db, adapter_key)
    assert_receive {:repair_close_adapter, ^adapter_key}
    refute_receive {:repair_close_adapter, _}, 50

    assert :ok = SessionLane.nudge("k1")
    assert_receive {:rate_runner, ^blocked_seq}, 500

    assert eventually(fn ->
             match?(
               {:ok, [["delivered"]]},
               DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [blocked_seq])
             )
           end)
  end

  # Turns queued behind a rate-limit park fence. Two assignments, both open and
  # holding only a queued turn (nothing has run, nothing has failed):
  #   * `asg_held_linked` was open when the incident opened, so the incident's
  #     affected-work snapshot links it;
  #   * `asg_held_after` is opened after the incident, so it is not linked.
  defp held_behind_fence!(ctx) do
    session = Org.get(ctx.db, "k1")
    adapter_key = {:claude, "shared", "testhost"}

    open_assignment = fn id, opened_at ->
      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 """
                 INSERT INTO assignments
                   (id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider)
                 VALUES (?1,'continue held work','k1','carla',?2,'open',?3,?4)
                 """,
                 [id, opened_at, session.harness, session.provider]
               )

      {:ok, seq} =
        Ledger.enqueue(ctx.db, %{
          session_key: "k1",
          message_id: "m-#{id}",
          origin: "agent:k1",
          prompt: "held behind the fence",
          assignment_id: id
        })

      seq
    end

    linked_seq = open_assignment.("asg_held_linked", 100)

    assert {:opened, incident} =
             HarnessHealth.observe(ctx.db, %{
               correlation_id: "held-fence-incident",
               harness: session.harness,
               host: session.host,
               failure_class: "rate-limit-dead",
               evidence_kind: "authoritative-provider",
               session_key: "k1",
               observed_at: 110,
               cause: "usage limit",
               principal: "process:tightbeam"
             })

    after_seq = open_assignment.("asg_held_after", 120)

    # The fixture is only meaningful while the fence stands and the incident is
    # open, and while neither turn has been started by anything.
    assert Tightbeam.HarnessProcess.parked?(ctx.db, adapter_key)
    assert HarnessHealth.get(ctx.db, incident.id).state == "open"

    assert {:ok, [["asg_held_linked"]]} =
             DB.query(
               ctx.db,
               "SELECT assignmentId FROM harness_health_assignments WHERE incidentId=?1",
               [incident.id]
             )

    assert {:ok, [[^linked_seq, "queued"], [^after_seq, "queued"]]} =
             DB.query(ctx.db, "SELECT seq,status FROM turns ORDER BY seq")

    %{incident: incident, adapter_key: adapter_key, linked_seq: linked_seq, after_seq: after_seq}
  end

  defp held_repair_handler(ctx) do
    {:ok, coordinator} = RepairCoordinatorStub.start_link({self(), :ok})

    ctx.catalog_base
    |> gateway_config(ctx.db, 0)
    |> Map.put(:adapter_coordinator, coordinator)
    |> Gateway.handlers()
    |> Map.fetch!("repair-assignment")
  end

  defp held_repair_call(ctx, assignment_id, action) do
    %{
      origin: "user:carla",
      principal: {:user, "carla"},
      lane_manager: ctx.lane,
      params: %{
        assignment_id: assignment_id,
        action: action,
        idempotency_key: "held-#{assignment_id}-#{action}"
      }
    }
  end

  # Whatever the action, and whether or not the incident links the assignment,
  # a turn queued behind a park fence gets one answer: it is held, not stuck.
  test "repair of a turn queued behind a park fence is refused as held, for every action", ctx do
    held = held_behind_fence!(ctx)
    handler = held_repair_handler(ctx)

    for assignment_id <- ["asg_held_after", "asg_held_linked"],
        action <- ["resume", "relaunch", "restart", "rerun", "tune"] do
      assert %{ok: false, code: "held_behind_incident", message: message} =
               handler.(held_repair_call(ctx, assignment_id, action))

      assert message =~ held.incident.id
      assert message =~ "rate-limit incident"
      assert message =~ "harness-health-retry #{held.incident.id}"
    end

    assert HarnessHealth.get(ctx.db, held.incident.id).state == "open"
    assert Tightbeam.HarnessProcess.parked?(ctx.db, held.adapter_key)
  end

  test "the held refusal names the assignment whose failure opened the incident", ctx do
    failed = failed_repair_route!(ctx, "asg_held_source", "rate-limit-dead", 60)

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO assignments
                 (id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider)
               VALUES ('asg_held_behind','later work','k1','carla',70,'open','claude','anthropic')
               """
             )

    {:ok, _} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m-asg_held_behind",
        origin: "agent:k1",
        prompt: "later work",
        assignment_id: "asg_held_behind"
      })

    handler = held_repair_handler(ctx)

    assert %{ok: false, code: "held_behind_incident", message: message} =
             handler.(held_repair_call(ctx, "asg_held_behind", "resume"))

    assert message =~ failed.incident.id
    assert message =~ "opened the incident is asg_held_source"

    # The failing assignment itself still repairs through its failed turn.
    assert %{ok: true, action: "resume"} =
             handler.(held_repair_call(ctx, "asg_held_source", "resume"))
  end

  # A refused repair must have no effect. These two ask the same refused resume
  # and fail if it reaches past the refusal.
  test "a refused resume of a held turn does not close the shared adapter", ctx do
    held = held_behind_fence!(ctx)
    handler = held_repair_handler(ctx)

    assert %{ok: false, code: "held_behind_incident"} =
             handler.(held_repair_call(ctx, "asg_held_linked", "resume"))

    refute_receive {:repair_close_adapter, _}, 100
    assert Tightbeam.HarnessProcess.parked?(ctx.db, held.adapter_key)
  end

  test "a refused resume of a held turn leaves the park fence standing", ctx do
    held = held_behind_fence!(ctx)
    handler = held_repair_handler(ctx)

    assert %{ok: false, code: "held_behind_incident"} =
             handler.(held_repair_call(ctx, "asg_held_linked", "resume"))

    assert Tightbeam.HarnessProcess.parked?(ctx.db, held.adapter_key)
    assert HarnessHealth.get(ctx.db, held.incident.id).state == "open"

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM turns WHERE status NOT IN ('queued')"
             )
  end

  # Not held (no fence), linked to the incident, only a queued turn: the repair
  # has no failed turn to rerun and must refuse before it touches anything.
  defp linked_without_failed_turn!(ctx, assignment_id, failure_class, observed_at) do
    session = Org.get(ctx.db, "k1")

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO assignments
                 (id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider)
               VALUES (?1,'queued only','k1','carla',?2,'open',?3,?4)
               """,
               [assignment_id, observed_at, session.harness, session.provider]
             )

    {:ok, _seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m-#{assignment_id}",
        origin: "agent:k1",
        prompt: "queued only",
        assignment_id: assignment_id
      })

    assert {:opened, incident} =
             HarnessHealth.observe(ctx.db, %{
               correlation_id: "linked-#{assignment_id}",
               harness: session.harness,
               host: session.host,
               failure_class: failure_class,
               evidence_kind: "authoritative-provider",
               session_key: "k1",
               observed_at: observed_at + 1,
               cause: failure_class,
               principal: "process:tightbeam"
             })

    refute Tightbeam.HarnessProcess.parked?(ctx.db, {:claude, "shared", "testhost"})
    incident
  end

  test "a refused restart with no failed turn does not close the shared adapter", ctx do
    linked_without_failed_turn!(ctx, "asg_restart_nofail", "adapter_unavailable", 200)
    handler = held_repair_handler(ctx)

    assert %{ok: false, code: "no_failed_turn"} =
             handler.(held_repair_call(ctx, "asg_restart_nofail", "restart"))

    refute_receive {:repair_close_adapter, _}, 100
  end

  test "a refused tune with no failed turn does not retune the session", ctx do
    linked_without_failed_turn!(ctx, "asg_tune_nofail", "model_unavailable", 300)
    handler = held_repair_handler(ctx)
    before = Org.get(ctx.db, "k1").model

    call = held_repair_call(ctx, "asg_tune_nofail", "tune")
    call = put_in(call, [:params, :model], "claude-sonnet-4-6")

    assert %{ok: false, code: "no_failed_turn"} = handler.(call)
    assert Org.get(ctx.db, "k1").model == before

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE content LIKE '%model retune%'")
  end

  # ---- the hold is readable, on every surface ----

  test "a queued turn behind a park fence reads as held on the turn, and others do not", ctx do
    held = held_behind_fence!(ctx)

    turn = StateResources.query_turn_by_seq(ctx.db, held.linked_seq) |> StateResources.turn()
    assert turn["status"] == "queued"
    assert turn["holdIncidentId"] == held.incident.id
    assert turn["holdFailureClass"] == "rate-limit-dead"
    assert is_integer(turn["holdSince"])
    assert turn["holdRelease"] =~ "harness-health-retry #{held.incident.id}"

    # Once the fence lifts the same turn reads as an ordinary queued turn.
    :ok = Tightbeam.HarnessProcess.complete_park(ctx.db, held.adapter_key)
    turn = StateResources.query_turn_by_seq(ctx.db, held.linked_seq) |> StateResources.turn()
    assert turn["status"] == "queued"
    refute Map.has_key?(turn, "holdSince")
    refute Map.has_key?(turn, "holdIncidentId")
  end

  test "a fence with no open incident still reads as held, with no incident named", ctx do
    session = Org.get(ctx.db, "k1")
    adapter_key = {:claude, "shared", "testhost"}
    {:ok, _} = Tightbeam.HarnessProcess.begin_park(ctx.db, adapter_key)

    {:ok, seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m-fence-only",
        origin: "agent:k1",
        prompt: "behind a bare fence"
      })

    turn = StateResources.query_turn_by_seq(ctx.db, seq) |> StateResources.turn()
    assert turn["holdIncidentId"] == nil
    assert turn["holdFailureClass"] == nil
    assert turn["holdRelease"] =~ "no open harness-health incident"

    hold = Tightbeam.HarnessHealth.Hold.for_host(ctx.db, session.harness, session.host)
    assert hold.incident_id == nil
    assert hold.since == turn["holdSince"]
  end

  test "the turn read and the host read agree about the same hold", ctx do
    held = held_behind_fence!(ctx)
    session = Org.get(ctx.db, "k1")

    hold = Tightbeam.HarnessHealth.Hold.for_host(ctx.db, session.harness, session.host)
    turn = StateResources.query_turn_by_seq(ctx.db, held.after_seq) |> StateResources.turn()

    assert {hold.incident_id, hold.failure_class, hold.since, hold.release} ==
             {turn["holdIncidentId"], turn["holdFailureClass"], turn["holdSince"],
              turn["holdRelease"]}
  end

  test "the opener can read a rate-limit hold and queued turns run after it clears", ctx do
    assert_quota_recovery(ctx, false)
  end

  test "quota recovery leaves an independent no-launch close fenced until it completes", ctx do
    assert_quota_recovery(ctx, true)
  end

  defp assert_quota_recovery(ctx, independent_close?) do
    held = held_behind_fence!(ctx)
    parent = self()

    lane =
      start_supervised!(
        {SessionLane,
         session_key: "k1",
         db: ctx.db,
         task_sup: Tightbeam.TurnTaskSupervisor,
         runner: fn turn ->
           send(parent, {:ran_held_turn, turn.seq})
           {:ok, %{text: "recovered"}}
         end}
      )

    incident_id = held.incident.id

    assert %{held: %{incident_id: ^incident_id}, taskPresent: false} =
             GenServer.call(lane, :diagnostic_snapshot)

    refute_received {:ran_held_turn, _}

    handler =
      ctx.catalog_base
      |> gateway_config(ctx.db, 0)
      |> Gateway.handlers()
      |> Map.fetch!("assignment-get")

    read = fn id ->
      handler.(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        params: %{assignment_id: id}
      })
    end

    for id <- ["asg_held_linked", "asg_held_after"] do
      assert %{heldBehind: behind} = read.(id)
      assert behind.incidentId == held.incident.id
      assert behind.failureClass == "rate-limit-dead"
      assert behind.release =~ "harness-health-retry #{held.incident.id}"
    end

    :ok = HarnessProcess.complete_park(ctx.db, held.adapter_key)
    assert HarnessHealth.get(ctx.db, incident_id).state == "open"

    for id <- ["asg_held_linked", "asg_held_after"] do
      refute Map.has_key?(read.(id), :heldBehind)
    end

    assert {:ok, :ok} =
             DB.transaction(ctx.db, &HarnessProcess.fence_in_txn(&1, held.adapter_key))

    if independent_close? do
      assert {:ok, :no_launch} = HarnessProcess.begin_close(ctx.db, held.adapter_key)
    end

    assert {:resolved, %{id: ^incident_id}} =
             HarnessHealth.resolve(ctx.db, %{
               correlation_id: "held-fence-resolved",
               harness: "claude",
               host: "testhost",
               failure_class: "rate-limit-dead",
               session_key: "k1",
               observed_at: 130,
               cause: "synthetic recovery",
               principal: "process:tightbeam"
             })

    if independent_close? do
      assert HarnessProcess.parked?(ctx.db, held.adapter_key)
      assert :ok = SessionLane.nudge("k1")
      assert %{taskPresent: false} = GenServer.call(lane, :diagnostic_snapshot)
      refute_received {:ran_held_turn, _}
      assert :ok = HarnessProcess.finish_close(ctx.db, held.adapter_key, :no_launch, :ok)
    end

    refute HarnessProcess.parked?(ctx.db, held.adapter_key)
    refute Map.has_key?(read.("asg_held_linked"), :heldBehind)

    assert :ok = SessionLane.nudge("k1")

    for seq <- [held.linked_seq, held.after_seq] do
      assert_receive {:ran_held_turn, ^seq}, 1_000

      assert eventually(fn ->
               match?(
                 {:ok, [["delivered"]]},
                 DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])
               )
             end)
    end
  end

  test "an assignment with a running turn is not held, though its queued follow-up is", ctx do
    session = Org.get(ctx.db, "k1")
    adapter_key = {:claude, "shared", "testhost"}

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO assignments
                 (id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider)
               VALUES ('asg_running_followup','executing','k1','carla',10,'open',?1,?2)
               """,
               [session.harness, session.provider]
             )

    enqueue = fn id ->
      {:ok, seq} =
        Ledger.enqueue(ctx.db, %{
          session_key: "k1",
          message_id: "m-#{id}",
          origin: "agent:k1",
          prompt: id,
          assignment_id: "asg_running_followup"
        })

      seq
    end

    running_seq = enqueue.("running")
    assert {:ok, %{seq: ^running_seq}} = Ledger.claim_next(ctx.db, "k1", "running-lane")
    followup_seq = enqueue.("follow-up")

    # Another session's rate limit sets the fence for the shared harness and host.
    {:ok, _} = Tightbeam.HarnessProcess.begin_park(ctx.db, adapter_key)

    assert Tightbeam.HarnessHealth.Hold.for_assignment(ctx.db, "asg_running_followup") == nil

    handler =
      ctx.catalog_base
      |> gateway_config(ctx.db, 0)
      |> Gateway.handlers()
      |> Map.fetch!("assignment-get")

    read =
      handler.(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        params: %{assignment_id: "asg_running_followup"}
      })

    refute Map.has_key?(read, :heldBehind)

    # The queued turn row itself still shows the hold; the running one does not.
    queued = StateResources.query_turn_by_seq(ctx.db, followup_seq) |> StateResources.turn()
    assert is_integer(queued["holdSince"])
    running = StateResources.query_turn_by_seq(ctx.db, running_seq) |> StateResources.turn()
    refute Map.has_key?(running, :holdSince)
    refute Map.has_key?(running, "holdSince")

    # Repair behaves as for any executing assignment: not the held refusal.
    repair = held_repair_handler(ctx)

    for action <- ["resume", "relaunch"] do
      assert %{ok: false, code: code} =
               repair.(held_repair_call(ctx, "asg_running_followup", action))

      refute code == "held_behind_incident"
    end
  end

  test "a lane that declines to start behind a fence records why for session-diagnose", ctx do
    held = held_behind_fence!(ctx)

    pid =
      start_supervised!(
        {SessionLane,
         session_key: "k1",
         db: ctx.db,
         task_sup: Tightbeam.TurnTaskSupervisor,
         runner: fn _turn -> flunk("a held turn must not start") end}
      )

    assert :ok = SessionLane.nudge("k1")
    refute_receive {:never, _}, 100

    assert %{held: %{incident_id: incident_id, failure_class: "rate-limit-dead"}} =
             GenServer.call(pid, :diagnostic_snapshot)

    assert incident_id == held.incident.id

    snapshot = Tightbeam.SessionDiagnose.snapshot("k1", %{db: ctx.db})
    assert %{status: "fenced", incidentId: ^incident_id} = snapshot.parkGate
    assert snapshot.parkGate.release =~ held.incident.id
  end

  defp failed_repair_route!(ctx, assignment_id, failure_class, observed_at) do
    session = Org.get(ctx.db, "k1")

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO assignments
                 (id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider)
               VALUES (?1,'continue held work','k1','carla',?2,'open',?3,?4)
               """,
               [assignment_id, observed_at, session.harness, session.provider]
             )

    {:ok, source_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m-#{assignment_id}",
        origin: "agent:k1",
        prompt: "continue held work",
        assignment_id: assignment_id
      })

    {:ok, claimed_turn} = Ledger.claim_next(ctx.db, "k1", "repair-fixture")

    :ok =
      Ledger.finish(ctx.db, source_seq, "failed", failure_class,
        owner_lease: claimed_turn.owner_lease
      )

    assert {:opened, incident} =
             HarnessHealth.observe(ctx.db, %{
               correlation_id: "route-#{assignment_id}",
               harness: session.harness,
               host: session.host,
               failure_class: failure_class,
               evidence_kind: "authoritative-provider",
               session_key: "k1",
               assignment_id: assignment_id,
               observed_at: observed_at,
               cause: failure_class,
               principal: "process:tightbeam"
             })

    %{
      assignment_id: assignment_id,
      source_seq: source_seq,
      incident: incident,
      session: session
    }
  end

  # Hosts assimilated before the endpoint file existed, and hosts whose org token
  # has since been rotated, must not need a second ceremony: boot re-provisions
  # every registered satellite, so the operator shell heals on restart.
  @tag cold_gateway: true, gateway_endpoint: true, tmp_dir: true
  test "children re-provisions the endpoint of an already-registered satellite", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_endpoint.exs",
      "guarded-gateway-endpoint: ok"
    )
  end

  @tag cold_gateway: true, gateway_audit: true, tmp_dir: true
  test "Proof 5: the boot audit logs conflicts without mutating and terminates on a synthetic cycle",
       %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_audit.exs",
      "guarded-gateway-audit: ok"
    )
  end

  @tag cold_gateway: true, gateway_mint: true, tmp_dir: true
  test "children mints a cli token when gateway.json is missing", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_missing.exs",
      "guarded-gateway-missing: ok"
    )
  end

  @tag cold_gateway: true, gateway_fresh_auth: true, tmp_dir: true
  test "fresh auth seeds Main while the model catalog is genuinely empty", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_fresh_auth.exs",
      "guarded-gateway-fresh-auth: ok"
    )
  end

  @tag cold_gateway: true, gateway_fresh_auth: true, tmp_dir: true
  test "an admin reads a freshly admitted Main while the model catalog is empty", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_fresh_main_detail.exs",
      "guarded-gateway-fresh-main-detail: ok"
    )
  end

  # Both spellings of the routability question reach the running catalog: the
  # fleet one that the catalog asks, and the per-harness one that validation and
  # boot ask. Written against the DEFAULT server, because that is the whole
  # difference between them and a spelling that raises instead of routing is not
  # an API at all.
  test "route answers the fleet and one harness alike, against the running catalog", _ctx do
    put_host_catalog("testhost", "claude", [{"tiered-here", ["low", "high"]}])

    assert {:ok, %{harness: "claude", provider: "anthropic"}} =
             ModelCatalog.route("testhost", Model.new("tiered-here", effort: "high"))

    assert {:ok, %{harness: "claude"}} =
             ModelCatalog.route("testhost", "claude", Model.new("tiered-here", effort: "high"))

    assert {:error, %Tightbeam.Unroutable{cause: :needs_effort}} =
             ModelCatalog.route("testhost", "claude", Model.new("tiered-here"))
  end

  test "an exact Claude id absent from the provider catalog reaches the local client", ctx do
    base_dir = role_test_base("claude-exact-model-passthrough")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    candidate = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})
    start_lane!(ctx.db, "k1")

    start_supervised!({Tightbeam.Firehose.Hub, name: Tightbeam.Firehose.Hub})

    :ok =
      Tightbeam.Firehose.Hub.register(Tightbeam.Firehose.Hub, self(), %{
        mode: :subscribed,
        db: ctx.db,
        user_id: "carla",
        is_admin: false
      })

    :ok =
      Tightbeam.Firehose.Hub.subscribe(Tightbeam.Firehose.Hub, self(), "initial-model-retune", %{
        "classes" => ["transition.recorded", "message.created"],
        "sessionKey" => "k1"
      })

    assert %{ok: true, model: "claude-opus-5-5", projection_committed: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_model", model: "claude-opus-5-5"}
             })

    assert_receive {:candidate_created, _sid,
                    %Model{family: "claude-opus-5-5", effort: nil, context: nil}}

    assert Org.get(ctx.db, "k1").model == Model.new("claude-opus-5-5")

    assert_receive {:firehose_notice, %{"class" => "transition.recorded"} = message_notice}
    assert_message_notice_matches_rest!(ctx.db, message_notice)
    assert message_notice["payload"]["marker"]["kind"] == "model-retune"
    :ok = Tightbeam.Firehose.Hub.delivered(Tightbeam.Firehose.Hub, self())
    :sys.get_state(Tightbeam.Firehose.Hub)
    refute_receive {:firehose_notice, %{"class" => "transition.recorded"}}, 0
    refute_receive {:firehose_notice, %{"class" => "message.created"}}, 0
  end

  test "an exact Claude id reaches the local client when remote inventory is unavailable", ctx do
    previous = Application.fetch_env(:tightbeam, :known_models)
    Application.put_env(:tightbeam, :known_models, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :known_models, value)
        :error -> Application.delete_env(:tightbeam, :known_models)
      end
    end)

    base_dir = role_test_base("claude-exact-model-unavailable-inventory")
    Archetypes.load!(base_dir)
    degrade_host_catalog("testhost", "claude", :refresh_failed)
    config = gateway_config(base_dir, ctx.db, 0)
    candidate = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})
    start_lane!(ctx.db, "k1")

    assert %{ok: true, model: "claude-opus-5-5", projection_committed: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_model", model: "claude-opus-5-5"}
             })

    assert_receive {:candidate_created, _sid, %Model{family: "claude-opus-5-5"}}
  end

  test "effort reporting uses exact advisory metadata only when the runtime entry is absent",
       ctx do
    previous = Application.fetch_env(:tightbeam, :known_models)
    Application.put_env(:tightbeam, :known_models, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :known_models, value)
        :error -> Application.delete_env(:tightbeam, :known_models)
      end
    end)

    start_supervised!({Tightbeam.KnownModels, base_dir: ctx.catalog_base})
    Archetypes.load!(role_test_base("known-model-effort"))
    model = Model.new("claude-haiku-5-5")
    Org.append_pointer(ctx.db, "k1", "known-effort-runtime", "created")
    adapter = start_supervised!({TuneAdapterStub, {self(), current_model: model}})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    degrade_host_catalog("testhost", "claude", :empty_inventory)

    status = Gateway.session_status("k1", ctx.db)
    assert status.display.modelFamily == "claude-haiku-5-5"
    assert status.modelCatalog.models == []
    assert %{supported: true, options: options} = status.capabilities.setReasoning
    assert Enum.map(options, & &1.value) == ["low", "medium", "high", "xhigh", "max"]

    put_host_catalog("testhost", "claude", [{"claude-haiku-5-5", ["low"]}])

    assert %{options: [%{value: "low"}]} =
             Gateway.session_status("k1", ctx.db).capabilities.setReasoning
  end

  test "retired Claude subscription effort tiers are shown with Known Models off", ctx do
    start_supervised!({Tightbeam.KnownModels, base_dir: System.tmp_dir!()})
    previous = Application.fetch_env(:tightbeam, :known_models)
    Application.delete_env(:tightbeam, :known_models)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :known_models, value)
        :error -> Application.delete_env(:tightbeam, :known_models)
      end
    end)

    Archetypes.load!(role_test_base("retired-claude-effort"))
    model = Model.new("claude-haiku-5-5")
    Org.append_pointer(ctx.db, "k1", "retired-effort-runtime", "created")
    adapter = start_supervised!({TuneAdapterStub, {self(), current_model: model}})
    start_supervised!({CoordinatorStub, {adapter, self()}})

    degrade_host_catalog("testhost", "claude", :refresh_failed)
    assert %{supported: false} = Gateway.session_status("k1", ctx.db).capabilities.setReasoning

    degrade_host_catalog("testhost", "claude", :subscription_catalog_unavailable)

    assert %{supported: true, options: options} =
             Gateway.session_status("k1", ctx.db).capabilities.setReasoning

    assert Enum.map(options, & &1.value) == ["low", "medium", "high", "xhigh", "max"]

    put_host_catalog("testhost", "claude", [{"claude-haiku-5-5", ["low"]}])

    assert %{options: [%{value: "low"}]} =
             Gateway.session_status("k1", ctx.db).capabilities.setReasoning
  end

  test "an exact Claude id reaches the local client despite remote effort restrictions", ctx do
    base_dir = role_test_base("claude-exact-model-remote-effort")
    Archetypes.load!(base_dir)
    put_host_catalog("testhost", "claude", [{"claude-opus-5-5", ["low"]}])
    config = gateway_config(base_dir, ctx.db, 0)
    candidate = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})
    start_lane!(ctx.db, "k1")

    assert %{ok: true, effort: "high", projection_committed: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_model", model: "claude-opus-5-5", effort: "high"}
             })

    assert_receive {:candidate_created, _sid, %Model{family: "claude-opus-5-5", effort: "high"}}
  end

  test "a missing credential remains a refusal when the model catalog is unavailable", ctx do
    base_dir = role_test_base("catalog-cred-legible")
    Archetypes.load!(base_dir)

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:credential_status, fn :openai, _host ->
        {:needs_onboarding, :missing}
      end)

    Org.set_harness(ctx.db, "k1", "codex", "openai", Model.new("gpt-5.6-sol"))

    # Force the session host's OWN derivation to have failed for a missing
    # credential — the catalog belongs to the host that will run the turn.
    empty_catalog({:needs_onboarding, :no_credential})

    assert %{message: message} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Credential check",
                 idempotency_key: "missing-credential-model",
                 harness: "codex",
                 model: "gpt-5.6-sol"
               }
             })

    # Names what is missing, on WHICH HOST, for which provider, and the repair —
    # and the host is the SESSION's, not the gateway's. Before per-host catalogs
    # this line sent the operator to the gateway to fix a satellite's grant.
    assert message =~ "openai"
    assert message =~ "no credential"
    refute message =~ "model catalog"

    # ...and never regresses to the bare inspected health term, which named
    # neither the provider, the host, nor the fix (sat-e2e mac-0726a S2).
    refute message =~ "for codex on host testhost: {:unavailable,"
  end

  test "Claude spawn checks the harness credential when the subscription catalog is absent",
       ctx do
    base_dir = role_test_base("claude-no-subscription-catalog")
    Archetypes.load!(base_dir)
    owner = self()
    empty_catalog(:subscription_catalog_unavailable)

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:credential_status, fn provider, host ->
        send(owner, {:checked_credential, provider, host})
        {:needs_onboarding, :missing}
      end)

    assert %{message: message} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:fixture-operator",
               session_key: nil,
               params: %{
                 display_name: "Claude credential check",
                 idempotency_key: "claude-missing-credential-model",
                 harness: "claude",
                 model: "future-claude-model"
               }
             })

    assert_receive {:checked_credential, :anthropic, "testhost"}
    assert message =~ "no credential"
    refute message =~ "model catalog"
  end

  @tag cold_gateway: true, gateway_refusal: true, tmp_dir: true
  test "children refuses a broken harness on PATH without creating any org artifact", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_refusal.exs",
      "guarded-gateway-refusal: ok"
    )
  end

  test "session projections never expose cli tokens", ctx do
    session = Org.get(ctx.db, "k1")
    base_dir = role_test_base("projection-leak")
    Archetypes.load!(base_dir)

    inspect =
      Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["inspect"].(%{
        origin: "user:carla",
        session_key: nil,
        params: %{}
      })

    assert [%{created_at: created_at}] = inspect.sessions
    assert created_at == session.created_at
    assert [%{topology_parent: topology_parent, spawned_by: spawned_by}] = inspect.sessions
    assert topology_parent == Org.personal_session_key("carla")
    assert spawned_by == session.spawned_by
    assert Payloads.stream_session(session)["topologyParent"] == topology_parent

    projections = [
      inspect,
      Payloads.stream_session(session),
      Gateway.session_status(session.session_key, ctx.db)
    ]

    Enum.each(projections, fn projection ->
      encoded = JSON.encode!(projection)
      refute encoded =~ "cliToken"
      refute encoded =~ "cli_token"
      refute encoded =~ session.cli_token
    end)
  end

  test "reconciliation cannot delete a rate-limit fence opened at its cleanup boundary", ctx do
    assignment_id = "asg_rate_reconcile_race"
    adapter_key = {:claude, "shared", "testhost"}
    session = Org.get(ctx.db, "k1")

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO assignments
                 (id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider)
               VALUES (?1,'continue held work','k1','carla',70,'open',?2,?3)
               """,
               [assignment_id, session.harness, session.provider]
             )

    {:ok, source_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m-rate-reconcile-race",
        origin: "agent:k1",
        prompt: "continue held work",
        assignment_id: assignment_id
      })

    {:ok, claimed_turn} = Ledger.claim_next(ctx.db, "k1", "rate-reconcile-race")

    :ok =
      Ledger.finish(ctx.db, source_seq, "failed", "rate-limit-dead",
        owner_lease: claimed_turn.owner_lease
      )

    # Reconciliation's cleanup-boundary fence delete runs only for a launch it
    # must kill itself: a live identified group that settlement proof refuses
    # (the process is alive) and the group kill then resolves. The bounded
    # sleep keeps the group alive through the kill and self-terminates if a
    # failed run leaks it.
    launch_opts =
      Tightbeam.HarnessProcess.prepare_launch(
        [
          cmd: [System.find_executable("sleep"), "120"],
          stderr_path: Path.join(ctx.catalog_base, "rate-reconcile-race.stderr"),
          process_identity_dir: ctx.catalog_base,
          process_helper: Path.expand("../cli/target/release/tightbeam", __DIR__)
        ],
        ctx.db,
        adapter_key
      )

    [launcher | launcher_args] = Keyword.fetch!(launch_opts, :cmd)

    _port =
      Port.open({:spawn_executable, launcher}, [:binary, :exit_status, {:args, launcher_args}])

    :ok =
      Tightbeam.HarnessProcess.capture_identity(
        ctx.db,
        Keyword.fetch!(launch_opts, :harness_process_launch_id)
      )

    prior_wait = Application.get_env(:tightbeam, :harness_process_identity_wait_ms)
    Application.put_env(:tightbeam, :harness_process_identity_wait_ms, 0)

    on_exit(fn ->
      if prior_wait,
        do: Application.put_env(:tightbeam, :harness_process_identity_wait_ms, prior_wait),
        else: Application.delete_env(:tightbeam, :harness_process_identity_wait_ms)
    end)

    race_db = :"rate_reconcile_race_db_#{System.unique_integer([:positive])}"
    proxy = start_supervised!({FenceDeleteRaceDB, {race_db, ctx.db, self()}})
    reconciliation = Task.async(fn -> Tightbeam.HarnessProcess.reconcile(race_db) end)

    assert_receive {:before_reconciled_fence_delete, ^proxy, 3}

    assert {:opened, incident} =
             HarnessHealth.observe(ctx.db, %{
               correlation_id: "rate-reconcile-race",
               harness: session.harness,
               host: session.host,
               failure_class: "rate-limit-dead",
               evidence_kind: "authoritative-provider",
               session_key: "k1",
               assignment_id: assignment_id,
               observed_at: 71,
               cause: "provider rate limit",
               principal: "process:tightbeam"
             })

    assert HarnessProcess.parked?(ctx.db, adapter_key)
    send(proxy, :release_reconciled_fence_delete)
    assert Task.await(reconciliation) == :ok
    assert HarnessProcess.parked?(ctx.db, adapter_key)
    assert HarnessHealth.get(ctx.db, incident.id).state == "open"

    assert {:ok, _released} = Tightbeam.HarnessProcess.reconcile_failed_parks(ctx.db)
    assert HarnessProcess.parked?(ctx.db, adapter_key)

    assert {:resolved, resolved} =
             HarnessHealth.resolve(ctx.db, %{
               correlation_id: "rate-reconcile-race-normal-success",
               harness: session.harness,
               host: session.host,
               failure_class: "rate-limit-dead",
               session_key: "k1",
               assignment_id: nil,
               observed_at: 72,
               cause: "normal success while the recovered park fence stood",
               principal: "agent:k1"
             })

    assert resolved.id == incident.id
    assert HarnessHealth.get(ctx.db, incident.id).state == "resolved"
    refute HarnessProcess.parked?(ctx.db, adapter_key)
  end

  @tag cold_gateway: true, gateway_no_harvest: true, tmp_dir: true
  test "children preserves authoritative credentials without importing abandoned homes", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_no_harvest.exs",
      "guarded-gateway-no-harvest: ok"
    )
  end

  @tag cold_gateway: true, gateway_mint: true, tmp_dir: true
  test "children mints a cli token when gateway.json is corrupt", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_corrupt.exs",
      "guarded-gateway-corrupt: ok"
    )
  end

  @tag cold_gateway: true, gateway_source_layout: true, tmp_dir: true
  test "children installs the release Rust CLI, and refuses instead of falling back", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      Path.join(tmp, "copy"),
      "live_base_gateway_source_copy.exs",
      "guarded-gateway-source-copy: ok"
    )

    Tightbeam.GuardRuntimeFixture.run!(
      Path.join(tmp, "missing"),
      "live_base_gateway_source_missing.exs",
      "guarded-gateway-source-missing: ok"
    )
  end

  @tag cold_gateway: true, gateway_release_layout: true, tmp_dir: true
  test "children installs the CLI from the RELEASE layout when there is no source tree", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_release_layout.exs",
      "guarded-gateway-release-layout: ok"
    )
  end

  @tag cold_gateway: true, gateway_shim: true, tmp_dir: true
  test "children installs the codex hook-trust shim and preserves missing or self-resolved codex",
       %{tmp_dir: tmp} do
    for phase <- ["copy", "missing", "self"] do
      Tightbeam.GuardRuntimeFixture.run!(
        Path.join(tmp, phase),
        "live_base_gateway_shim_#{phase}.exs",
        "guarded-gateway-shim-#{phase}: ok"
      )
    end
  end

  test "wake idempotency replays one scheduled wake", ctx do
    wake = Gateway.handlers(gateway_config("/tmp", ctx.db, 0))["wake"]
    due_at = System.system_time(:millisecond) + 60_000

    call = %{
      origin: "process:scheduler",
      principal: {:process, "scheduler"},
      session_key: "k1",
      params: %{prompt: "follow up", at: due_at, idempotency_key: "schedule-1"}
    }

    first = wake.(call)
    second = wake.(call)

    assert first.wake_id == second.wake_id
    assert first == second
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")
  end

  @tag prod_id_replacement: true
  test "wake handler derives prod sender identity from its principal", ctx do
    wake = Gateway.handlers(gateway_config("/tmp", ctx.db, 0))["wake"]
    due_at = System.system_time(:millisecond) + 60_000

    call = fn sender, prompt ->
      %{
        origin: "process:#{sender}",
        principal: {:process, sender},
        session_key: "k1",
        params: %{
          prompt: prompt,
          at: due_at,
          prod_id: "page",
          idempotency_key: "#{sender}-#{prompt}"
        }
      }
    end

    first = wake.(call.("bridge", "first"))
    other = wake.(call.("other", "other sender"))
    second = wake.(call.("bridge", "second"))
    latest = wake.(call.("bridge", "revised"))

    assert first.replaced_wake_ids == []
    assert other.replaced_wake_ids == []
    assert second.replaced_wake_ids == [first.wake_id]
    assert latest.replaced_wake_ids == [second.wake_id]
    assert wake.(call.("bridge", "revised")) == latest
    assert wake.(call.("bridge", "first")).replaced_wake_ids == []
    assert wake.(call.("bridge", "second")).replaced_wake_ids == [first.wake_id]

    ordinary_call = call.("bridge", "ordinary")
    ordinary = wake.(%{ordinary_call | params: Map.delete(ordinary_call.params, :prod_id)})
    refute Map.has_key?(ordinary, :replaced_wake_ids)

    refute Map.has_key?(
             wake.(%{ordinary_call | params: Map.delete(ordinary_call.params, :prod_id)}),
             :replaced_wake_ids
           )

    assert Wakes.get(ctx.db, first.wake_id).state == "canceled"
    assert Wakes.get(ctx.db, other.wake_id).state == "pending"
    assert Wakes.get(ctx.db, latest.wake_id).state == "pending"

    assert {:ok, [["process", "bridge", "page"]]} =
             DB.query(
               ctx.db,
               "SELECT senderKind,senderId,prodId FROM queued_message_prod_requests WHERE wakeId=?1",
               [latest.wake_id]
             )
  end

  test "process inspect includes ordinary session and wake visibility", ctx do
    base_dir = role_test_base("process-inspect")
    Archetypes.load!(base_dir)

    own =
      Wakes.schedule(ctx.db, %{
        session_key: "k1",
        origin: "process:scheduler",
        prompt: "own wake",
        due_at: 2_000
      })

    other =
      Wakes.schedule(ctx.db, %{
        session_key: "k1",
        origin: "process:other",
        prompt: "other wake",
        due_at: 1_000
      })

    inspect_handler = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["inspect"]

    result =
      inspect_handler.(%{
        origin: "process:scheduler",
        principal: {:process, "scheduler"},
        params: %{},
        session_key: nil
      })

    assert Enum.any?(result.sessions, &(&1.session_key == "k1"))

    assert Enum.any?(
             result.wakes,
             &(&1.wake_id == own.wake_id and &1.origin == "process:scheduler")
           )

    assert Enum.any?(
             result.wakes,
             &(&1.wake_id == other.wake_id and &1.origin == "process:other")
           )
  end

  test "sender cancel-wake retracts only its own pending notices", ctx do
    own =
      Wakes.schedule(ctx.db, %{
        session_key: "k1",
        origin: "agent:role-at-send",
        creator_session_key: "k1",
        prompt: "own wake",
        due_at: 1_000
      })

    other =
      Wakes.schedule(ctx.db, %{
        session_key: "k1",
        origin: "session:k2",
        prompt: "other wake",
        due_at: 2_000
      })

    handlers = Gateway.handlers(gateway_config("/tmp", ctx.db, 0))
    Rules.load!(System.tmp_dir!(), Map.keys(handlers))

    assert {:ok, %{canceled: true}} =
             Dispatch.dispatch(ctx.db, handlers, %{
               verb: "wake",
               origin: "agent:role-after-rebind",
               principal: {:session, "k1"},
               session_key: "k1",
               params: %{cancel_wake_id: own.wake_id}
             })

    assert {:ok, [[event_id, causal_source_id]]} =
             DB.query(
               ctx.db,
               """
               SELECT e.id, c.causalSourceId
               FROM events e
               JOIN wake_cancellations c ON c.causalSourceId=CAST(e.id AS TEXT)
               WHERE c.wakeId=?1 AND e.kind='verb' AND e.verb='wake'
               """,
               [own.wake_id]
             )

    assert causal_source_id == Integer.to_string(event_id)

    assert {:ok, %{canceled: false}} =
             Dispatch.dispatch(ctx.db, handlers, %{
               verb: "wake",
               origin: "agent:role-after-rebind",
               principal: {:session, "k1"},
               session_key: "k1",
               params: %{cancel_wake_id: other.wake_id}
             })

    assert Wakes.get(ctx.db, own.wake_id).state == "canceled"
    assert Wakes.get(ctx.db, other.wake_id).state == "pending"

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wake_cancellations WHERE wakeId=?1",
               [other.wake_id]
             )
  end

  test "public sender cancel rolls its accepted event and carrier back with the wake transition",
       ctx do
    wake =
      Wakes.schedule(ctx.db, %{
        session_key: "k1",
        origin: "agent:role-at-send",
        creator_session_key: "k1",
        prompt: "rollback wake",
        due_at: 1_000
      })

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        CREATE TRIGGER force_gateway_cancel_rollback
        BEFORE UPDATE OF state ON wakes
        WHEN OLD.wakeId='#{wake.wake_id}' AND NEW.state='canceled'
        BEGIN
          SELECT RAISE(ABORT, 'forced gateway cancellation rollback');
        END;
        """
      )

    handlers = Gateway.handlers(gateway_config("/tmp", ctx.db, 0))
    Rules.load!(System.tmp_dir!(), Map.keys(handlers))

    assert {:error, %{code: "server_error", message: message}} =
             Dispatch.dispatch(ctx.db, handlers, %{
               verb: "wake",
               origin: "agent:role-after-rebind",
               principal: {:session, "k1"},
               session_key: "k1",
               params: %{cancel_wake_id: wake.wake_id}
             })

    assert message =~ "forced gateway cancellation rollback"

    assert Wakes.get(ctx.db, wake.wake_id).state == "pending"

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wake_cancellations WHERE wakeId=?1",
               [wake.wake_id]
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               """
               SELECT COUNT(*) FROM events
               WHERE verb='wake' AND json_valid(payload)
                 AND json_extract(payload, '$.canceled')=1
               """,
               []
             )
  end

  @tag cold_gateway: true, gateway_role_binding: true, tmp_dir: true
  @tag pr230_behavior_repair: true
  test "role wakes late-bind at fire time and deleted roles fail visibly", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_role_binding.exs",
      "guarded-gateway-role-binding: ok"
    )
  end

  @tag cold_gateway: true, gateway_removed_batch: true, tmp_dir: true
  @tag pr230_behavior_repair: true
  test "removed role at readiness fails visibly without claiming delivery", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_removed_batch.exs",
      "guarded-gateway-removed-batch: ok"
    )
  end

  @tag pr230_behavior_repair: true
  test "inspect exposes batch refs and denies a batch when any source is unauthorized", ctx do
    base_dir = role_test_base("notice-batch-inspect")
    Archetypes.load!(base_dir)
    other = create_session(ctx.db, "agent:batch-other-owner", "tron")

    first =
      Wakes.schedule(ctx.db, %{
        session_key: "k1",
        origin: "process:tightbeam",
        prompt: "first authorized member",
        due_at: 0,
        class: "fyi"
      })

    second =
      Wakes.schedule(ctx.db, %{
        session_key: "k1",
        origin: "process:tightbeam",
        prompt: "second authorized member",
        due_at: 0,
        class: "fyi"
      })

    assert NoticeBatcher.source_refs(ctx.db, first.wake_id) == []
    assert NoticeBatcher.source_refs(ctx.db, second.wake_id) == []

    assert [carrier_id] =
             NoticeBatcher.recover(ctx.db, System.system_time(:millisecond),
               conn_registry: ctx.registry,
               lane_manager: ctx.lane
             )

    [%{batch_id: batch_id}] = NoticeBatcher.source_refs(ctx.db, first.wake_id)

    assert [%{batch_id: ^batch_id, delivery_wake_id: ^carrier_id}] =
             NoticeBatcher.source_refs(ctx.db, first.wake_id)

    assert [%{batch_id: ^batch_id}] = NoticeBatcher.source_refs(ctx.db, second.wake_id)

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='notice_batching_lane_policies'"
             )

    inspect = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["inspect"]

    readable =
      inspect.(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: nil,
        params: %{batch_id: batch_id}
      })

    assert %{member_count: 2, members: members} = readable.batch
    assert Enum.map(members, & &1.source_wake_id) == [first.wake_id, second.wake_id]

    assert %{batch_refs: [%{batch_id: ^batch_id}]} =
             Enum.find(readable.wakes, &(&1.wake_id == first.wake_id))

    {:ok, _} =
      DB.query(ctx.db, "UPDATE wakes SET sessionKey=?2 WHERE wakeId=?1", [
        second.wake_id,
        other.session_key
      ])

    denied =
      inspect.(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: nil,
        params: %{batch_id: batch_id}
      })

    assert denied.batch == nil
    assert Enum.any?(denied.wakes, &(&1.wake_id == first.wake_id))
    refute Enum.any?(denied.wakes, &(&1.wake_id == second.wake_id))
  end

  test "R2.1-R2.3 ephemeral spawn stamps its caller without a role or work item", ctx do
    base_dir = role_test_base("ephemeral-spawn")
    dir = Path.join([base_dir, "identity", "archetypes"])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "helper.toml"), "name = \"helper\"\nephemeral = true\n")
    Archetypes.load!(base_dir)
    ensure_global_registry()
    Roles.create!(ctx.db, "caller", "carla", "k1")
    spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["spawn"]
    params = %{display_name: "Inspect", archetype: "helper", idempotency_key: "ephemeral-spawn"}
    call = %{origin: "agent:caller", session_key: nil, params: params}
    assert %{session_key: key} = spawn.(call)
    assert Tightbeam.Ephemeral.caller(ctx.db, key) == "k1"
    assert Org.get(ctx.db, key).handle == nil

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE holderKey=?1", [key])

    assert %{session_key: ^key} = spawn.(call)

    assert %{code: "unknown_caller"} =
             spawn.(%{
               call
               | origin: "session:k1",
                 params: %{params | idempotency_key: "session-helper"}
             })

    assert %{code: "ephemeral_requires_caller"} =
             spawn.(%{
               call
               | origin: "user:carla",
                 params: %{params | idempotency_key: "no-caller"}
             })

    assert %{code: "ephemeral_obligation"} =
             spawn.(%{
               call
               | params: Map.merge(params, %{idempotency_key: "bound", work_item_id: "card"})
             })
  end

  test "spawn --name refuses held names clearly and replays the successful key", ctx do
    base_dir = role_test_base("spawn")
    Archetypes.load!(base_dir)

    start_supervised!(%{
      id: :spawn_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["spawn"]

    spawn_call = %{
      origin: "user:carla",
      session_key: nil,
      params: %{
        display_name: "Builder",
        handle: "builder",
        idempotency_key: "spawn-builder"
      }
    }

    created = spawn.(spawn_call)

    assert %{name: "builder", bound_session_key: key, owner_user_id: "carla"} =
             Roles.get(ctx.db, "builder")

    assert key == created.session_key
    assert Org.get(ctx.db, key).handle == "builder"
    assert Org.get(ctx.db, key).model == Model.new("claude-fable-5")
    workdir_paths_before = Path.wildcard(Path.join(base_dir, "**/*")) |> Enum.sort()

    replay = spawn.(spawn_call)

    assert %{session_key: ^key, handle: "builder"} = replay

    spawn_with_name = fn handle, idempotency_key, display_name ->
      spawn.(%{
        spawn_call
        | params:
            Map.merge(spawn_call.params, %{
              display_name: display_name,
              handle: handle,
              idempotency_key: idempotency_key
            })
      })
    end

    {:ok, [[sessions_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM sessions")
    {:ok, [[roles_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM roles")
    {:ok, [[wakes_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")

    assert %{code: "name_taken", message: active_message} =
             spawn_with_name.(
               "builder",
               "spawn-builder-active-duplicate",
               "Duplicate active handle"
             )

    assert active_message =~ key
    assert active_message =~ "(active)"
    assert active_message =~ "office builder is currently bound to session #{key} (active)"
    assert Roles.get(ctx.db, "builder").bound_session_key == key
    assert {:ok, [[^sessions_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM sessions")
    assert {:ok, [[^roles_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM roles")
    assert {:ok, [[^wakes_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")
    assert Path.wildcard(Path.join(base_dir, "**/*")) |> Enum.sort() == workdir_paths_before
    owner_user_id = String.replace_prefix(spawn_call.origin, "user:", "")

    assert Idempotency.get(ctx.db, owner_user_id, "spawn", "spawn-builder-active-duplicate") ==
             nil

    Org.retire(ctx.db, key, spawn_call.origin, 1_000)
    assert Org.get(ctx.db, key).state == "retired"

    {:ok, [[sessions_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM sessions")
    {:ok, [[roles_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM roles")
    {:ok, [[wakes_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")

    Roles.create!(ctx.db, "taken", "carla", nil)

    assert %{code: "name_taken", message: retired_message} =
             spawn_with_name.(
               "builder",
               "spawn-builder-retired-duplicate",
               "Must refuse retired handle"
             )

    assert retired_message =~ key
    assert retired_message =~ "(retired)"
    assert retired_message =~ "office builder is currently bound to session #{key} (retired)"
    assert Roles.get(ctx.db, "builder").bound_session_key == key
    assert {:ok, [[^sessions_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM sessions")
    assert {:ok, [[roles_after]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM roles")
    assert roles_after == roles_before + 1
    assert {:ok, [[^wakes_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")
    assert Path.wildcard(Path.join(base_dir, "**/*")) |> Enum.sort() == workdir_paths_before

    assert Idempotency.get(ctx.db, owner_user_id, "spawn", "spawn-builder-retired-duplicate") ==
             nil

    assert %{code: "name_taken", message: office_message} =
             spawn_with_name.("taken", "spawn-office-only", "Office only")

    assert office_message =~ "office taken holds the name"
    assert office_message =~ "office taken is currently unbound"
    assert Roles.get(ctx.db, "taken").bound_session_key == nil
    assert {:ok, [[^sessions_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM sessions")
    assert {:ok, [[^roles_after]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM roles")
    assert {:ok, [[^wakes_before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")
    assert Path.wildcard(Path.join(base_dir, "**/*")) |> Enum.sort() == workdir_paths_before
    assert Idempotency.get(ctx.db, owner_user_id, "spawn", "spawn-office-only") == nil
  end

  test "spawn refuses a selected durable fence before creating sessions or first-turn work",
       ctx do
    base_dir = role_test_base("spawn-fence")
    ensure_global_registry()

    {:ok, :no_launch} =
      Tightbeam.HarnessProcess.begin_park(ctx.db, {:claude, "shared", "testhost"})

    before = spawn_creation_counts(ctx.db)

    for {where, suffix} <- [
          {["*"], "wildcard"},
          {["testhost"], "single"},
          {["testhost", "testhost-b"], "multiple"}
        ] do
      manifests = Path.join([base_dir, "identity", "archetypes"])
      File.mkdir_p!(manifests)

      File.write!(Path.join(manifests, "default.toml"), """
      name = "default"
      where = #{inspect(where)}
      """)

      Archetypes.load!(base_dir)
      spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["spawn"]

      for {selection, mode} <- [
            {%{}, "default"},
            {%{harness: "claude", model: "claude-fable-5", host: "testhost"}, "explicit"}
          ] do
        key = "spawn-fenced-#{suffix}-#{mode}"

        assert %{code: "harness_fenced", message: message} =
                 spawn.(%{
                   origin: "user:carla",
                   session_key: nil,
                   params:
                     Map.merge(
                       %{
                         display_name: "Fenced #{suffix} #{mode}",
                         handle: key,
                         idempotency_key: key
                       },
                       selection
                     )
                 })

        assert message =~ "claude"
        assert message =~ "testhost"
        assert message =~ "fenced"
        assert spawn_creation_counts(ctx.db) == before
        assert Idempotency.get(ctx.db, "carla", "spawn", key) == nil
        assert Roles.get(ctx.db, key) == nil
      end
    end
  end

  test "spawn checks the first preference's harness without falling back to another host or model",
       ctx do
    base_dir = placement_test_base("spawn-preference-fence", ["testhost-d", "testhost-b"])
    ensure_global_registry()
    manifest = Path.join([base_dir, "identity", "archetypes", "default.toml"])

    File.write!(
      manifest,
      File.read!(manifest) <>
        """

        [defaults]
        harness = "claude"

        [[model_preferences]]
        harness = "codex"
        model = "gpt-5.6-sol"
        effort = "medium"

        [[model_preferences]]
        harness = "claude"
        model = "claude-fable-5"
        """
    )

    Archetypes.load!(base_dir)

    register_hosts(ctx.db, %{
      "testhost-d" => %{ssh: "testhost-d", base_dir: "/srv/testhost-d", cli_bin: nil},
      "testhost-b" => %{ssh: "testhost-b", base_dir: "/srv/testhost-b", cli_bin: nil}
    })

    {:ok, :no_launch} =
      Tightbeam.HarnessProcess.begin_park(ctx.db, {:codex, "shared", "testhost-d"})

    config = gateway_config(base_dir, ctx.db, 0) |> Map.put(:sh, &successful_readiness_probe/1)
    spawn = Gateway.handlers(config)["spawn"]
    before = spawn_creation_counts(ctx.db)

    for selection <- [%{}, %{host: "testhost-d"}] do
      assert %{code: "harness_fenced", message: message} =
               spawn.(%{
                 origin: "user:carla",
                 session_key: nil,
                 params:
                   Map.merge(
                     %{display_name: "Preference fenced", idempotency_key: "preference-fenced"},
                     selection
                   )
               })

      assert message =~ "codex"
      assert message =~ "testhost-d"
      assert spawn_creation_counts(ctx.db) == before
    end

    assert %{session_key: key} =
             spawn.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Explicit alternative",
                 harness: "claude",
                 model: "claude-fable-5",
                 idempotency_key: "explicit-alternative"
               }
             })

    assert %{harness: "claude", host: "testhost-d"} = Org.get(ctx.db, key)
  end

  test "spawn refuses a first preference that became disabled after manifest load", ctx do
    Application.put_env(:tightbeam, :registry_routes, true)
    previous = Application.get_env(:tightbeam, :enabled_dormant_harnesses)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:tightbeam, :enabled_dormant_harnesses, previous),
        else: Application.delete_env(:tightbeam, :enabled_dormant_harnesses)
    end)

    Application.put_env(:tightbeam, :enabled_dormant_harnesses, [:cursor])
    base_dir = placement_test_base("spawn-disabled-first-preference", ["testhost"])
    manifest = Path.join([base_dir, "identity", "archetypes", "default.toml"])

    File.write!(
      manifest,
      File.read!(manifest) <>
        """

        [[model_preferences]]
        harness = "cursor"
        model = "auto"

        [[model_preferences]]
        harness = "claude"
        model = "claude-fable-5"
        """
    )

    Archetypes.load!(base_dir)

    register_hosts(ctx.db, %{
      "testhost" => %{ssh: "testhost", base_dir: "/srv/test", cli_bin: nil}
    })

    Application.put_env(:tightbeam, :enabled_dormant_harnesses, [])
    spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["spawn"]
    counts = spawn_creation_counts(ctx.db)

    assert %{code: "config_denied", detail: %{code: "unknown_harness"}} =
             spawn.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Disabled first preference",
                 host: "testhost",
                 idempotency_key: "disabled-first-preference"
               }
             })

    assert spawn_creation_counts(ctx.db) == counts
    assert Idempotency.get(ctx.db, "carla", "spawn", "disabled-first-preference") == nil
  end

  test "spawn uses an enabled first preference despite a disabled cached default", ctx do
    Application.put_env(:tightbeam, :registry_routes, true)
    ensure_global_registry()
    previous = Application.get_env(:tightbeam, :enabled_dormant_harnesses)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:tightbeam, :enabled_dormant_harnesses, previous),
        else: Application.delete_env(:tightbeam, :enabled_dormant_harnesses)
    end)

    Application.put_env(:tightbeam, :enabled_dormant_harnesses, [:cursor])
    base_dir = placement_test_base("spawn-disabled-cached-default", ["testhost-b"])
    manifest = Path.join([base_dir, "identity", "archetypes", "default.toml"])

    File.write!(
      manifest,
      File.read!(manifest) <>
        """

        [defaults]
        harness = "cursor"
        model = "auto"

        [[model_preferences]]
        harness = "claude"
        model = "claude-fable-5"
        """
    )

    Archetypes.load!(base_dir)

    register_hosts(ctx.db, %{
      "testhost-b" => %{ssh: "testhost-b", base_dir: "/srv/testhost-b", cli_bin: nil}
    })

    Application.put_env(:tightbeam, :enabled_dormant_harnesses, [])
    config = gateway_config(base_dir, ctx.db, 0) |> Map.put(:sh, &successful_readiness_probe/1)
    spawn = Gateway.handlers(config)["spawn"]

    assert %{session_key: key} =
             spawn.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Enabled first preference",
                 idempotency_key: "enabled-first-preference"
               }
             })

    assert %{
             harness: "claude",
             provider: "anthropic",
             model: %Model{family: "claude-fable-5"},
             host: "testhost-b"
           } = Org.get(ctx.db, key)
  end

  test "spawn precedence is unchanged by registry routes for explicit and preferred harnesses",
       ctx do
    ensure_global_registry()
    base_dir = placement_test_base("spawn-precedence-routes", ["testhost-b"])
    manifest = Path.join([base_dir, "identity", "archetypes", "default.toml"])

    File.write!(
      manifest,
      File.read!(manifest) <>
        """

        [defaults]
        harness = "claude"

        [[model_preferences]]
        harness = "codex"
        model = "gpt-5.6-sol"
        effort = "medium"
        """
    )

    Archetypes.load!(base_dir)

    register_hosts(ctx.db, %{
      "testhost-b" => %{ssh: "testhost-b", base_dir: "/srv/testhost-b", cli_bin: nil}
    })

    put_host_catalog("testhost-b", "claude", [{"claude-fable-5", [], :anthropic}])
    put_host_catalog("testhost-b", "codex", [{"gpt-5.6-sol", ["medium"], :openai}])

    sh = fn command ->
      script = Enum.join(command, " ")

      case Enum.find(
             [Tightbeam.Harness.Claude, Tightbeam.Harness.Codex],
             &String.contains?(script, "/#{&1.install_package()}/package.json")
           ) do
        nil -> {"", 0}
        adapter -> {JSON.encode!(%{"version" => adapter.adapter_version()}), 0}
      end
    end

    spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0) |> Map.put(:sh, sh))["spawn"]

    for routes? <- [false, true] do
      Application.put_env(:tightbeam, :registry_routes, routes?)

      # An explicit harness turns the preference ring off.
      assert %{session_key: explicit} =
               spawn.(%{
                 origin: "user:carla",
                 session_key: nil,
                 params: %{
                   display_name: "Explicit harness #{routes?}",
                   harness: "claude",
                   idempotency_key: "explicit-harness-#{routes?}"
                 }
               })

      assert %{harness: "claude", provider: "anthropic", host: "testhost-b"} =
               Org.get(ctx.db, explicit)

      # Without a harness or model the first preference beats the defaults.
      assert %{session_key: preferred} =
               spawn.(%{
                 origin: "user:carla",
                 session_key: nil,
                 params: %{
                   display_name: "Preferred harness #{routes?}",
                   idempotency_key: "preferred-harness-#{routes?}"
                 }
               })

      assert %{
               harness: "codex",
               provider: "openai",
               model: %Model{family: "gpt-5.6-sol"},
               host: "testhost-b"
             } = Org.get(ctx.db, preferred)
    end
  end

  test "spawn allows other fence scopes and running launches, and replays success after a fence",
       ctx do
    base_dir = role_test_base("spawn-fence-scopes")
    Archetypes.load!(base_dir)
    ensure_global_registry()

    for key <- [
          {:codex, "shared", "testhost"},
          {:claude, "shared", "testhost-b"},
          {:claude, "dedicated", "testhost"}
        ] do
      {:ok, :no_launch} = Tightbeam.HarnessProcess.begin_park(ctx.db, key)
    end

    {:ok, _} =
      DB.query(ctx.db, """
      INSERT INTO harness_processes
        (launchId, adapterKey, harness, preset, host, helperPath, identityPath, launchSequence, state, createdAt)
      VALUES ('spawn-running', 'claude:shared@testhost', 'claude', 'shared', 'testhost',
              '/synthetic/helper', '/synthetic/identity', 1, 'running', 1)
      """)

    assert Tightbeam.HarnessProcess.fenced?(ctx.db, {:claude, "shared", "testhost"})
    refute Tightbeam.HarnessProcess.parked?(ctx.db, {:claude, "shared", "testhost"})
    spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["spawn"]

    call = %{
      origin: "user:carla",
      session_key: nil,
      params: %{display_name: "Unfenced spawn", idempotency_key: "unfenced-spawn"}
    }

    assert %{session_key: key} = spawn.(call)
    assert %{harness: "claude", host: "testhost"} = Org.get(ctx.db, key)
    before_replay = spawn_creation_counts(ctx.db)

    assert {:ok, %{state: "park_requested"}} =
             Tightbeam.HarnessProcess.begin_park(ctx.db, {:claude, "shared", "testhost"})

    assert %{session_key: ^key} = spawn.(call)
    assert spawn_creation_counts(ctx.db) == before_replay
  end

  defp spawn_creation_counts(db) do
    for table <- ["sessions", "turns", "messages", "wire_idempotency", "roles"] do
      {:ok, [[count]]} = DB.query(db, "SELECT COUNT(*) FROM #{table}")
      {table, count}
    end
  end

  test "fresh PDO and orchestrator spawns resolve their defaults without changing coder choice",
       ctx do
    base_dir = role_test_base("engineering-default-spawn")
    codex_auth = Tightbeam.Homes.home_path(base_dir, "testhost", :codex)
    File.mkdir_p!(codex_auth)
    File.write!(Path.join(codex_auth, "auth.json"), "test-token")
    learn_engineering_identity_without_apply_fixture_skills!(base_dir)
    ensure_global_registry()

    put_host_catalog("testhost", "codex", [
      {"gpt-6-sol", ["low"], :openai},
      {"gpt-6-luna", ["max"], :openai}
    ])

    handlers = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))
    spawn = handlers["spawn"]

    assert %{setting: "default-archetype", value: "agentic-engineering.pdo"} =
             handlers["config"].(%{
               origin: "user:carla",
               params: %{
                 action: "set",
                 setting: "default-archetype",
                 value: "agentic-engineering.pdo"
               }
             })

    assert %{session_key: default_pdo_key} =
             spawn.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Fresh default PDO",
                 idempotency_key: "fresh-default-pdo"
               }
             })

    assert %{archetype: "agentic-engineering.pdo", harness: "codex", provider: "openai"} =
             Org.get(ctx.db, default_pdo_key)

    assert Org.get(ctx.db, default_pdo_key).model ==
             Model.new("gpt-6-sol", effort: "low")

    for {archetype, family, effort} <- [
          {"agentic-engineering.pdo", "gpt-6-sol", "low"},
          {"agentic-engineering.orchestrator", "gpt-6-luna", "max"}
        ] do
      assert %{session_key: key} =
               spawn.(%{
                 origin: "user:carla",
                 session_key: nil,
                 params: %{
                   display_name: "Fresh #{archetype}",
                   archetype: archetype,
                   idempotency_key: "fresh-#{archetype}"
                 }
               })

      assert %{archetype: ^archetype, harness: "codex", provider: "openai"} = Org.get(ctx.db, key)

      assert Org.get(ctx.db, key).model == Model.new(family, effort: effort)
    end

    assert %{session_key: coder_key} =
             spawn.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Fresh coder",
                 archetype: "agentic-engineering.coder",
                 idempotency_key: "fresh-coder"
               }
             })

    assert Org.get(ctx.db, coder_key).model == Model.new("gpt-6-luna", effort: "max")
  end

  test "spawn has no session-count gate when the cap is unset", ctx do
    base_dir = role_test_base("spawn-unlimited")
    Archetypes.load!(base_dir)

    start_supervised!(%{
      id: :spawn_unlimited_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    for index <- 1..50 do
      Org.create(ctx.db, %{
        session_key: "agent:existing-#{index}",
        display_name: "Existing #{index}",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("claude-fable-5")
      })
    end

    spawn =
      base_dir
      |> gateway_config(ctx.db, 0)
      |> Map.delete(:max_live_sessions_per_user)
      |> Gateway.handlers()
      |> Map.fetch!("spawn")

    assert %{session_key: session_key} =
             spawn.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Fifty-first worker",
                 idempotency_key: "spawn-unlimited"
               }
             })

    assert Org.get(ctx.db, session_key).state == "active"
  end

  test "spawn enforces an explicit positive session cap", ctx do
    base_dir = role_test_base("spawn-capped")
    Archetypes.load!(base_dir)

    spawn =
      base_dir
      |> gateway_config(ctx.db, 0)
      |> Map.put(:max_live_sessions_per_user, 1)
      |> Gateway.handlers()
      |> Map.fetch!("spawn")

    assert %{code: "cap_exceeded", message: message} =
             spawn.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Over cap",
                 idempotency_key: "spawn-capped"
               }
             })

    assert message =~ "live-session cap (1) reached for carla"
    assert Idempotency.get(ctx.db, "carla", "spawn", "spawn-capped") == nil
  end

  test "concurrent spawns cannot exceed an explicit positive session cap", ctx do
    parent = self()
    base_dir = role_test_base("spawn-cap-race")
    Archetypes.load!(base_dir)

    start_supervised!(%{
      id: :spawn_cap_race_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    spawn =
      base_dir
      |> gateway_config(ctx.db, 0)
      |> Map.put(:max_live_sessions_per_user, 2)
      |> Map.put(:credential_status, fn _provider ->
        send(parent, {:past_cap_precheck, self()})

        receive do
          :continue -> :onboarded
        end
      end)
      |> Gateway.handlers()
      |> Map.fetch!("spawn")

    tasks =
      for index <- 1..2 do
        Task.async(fn ->
          spawn.(%{
            origin: "user:carla",
            session_key: nil,
            params: %{
              display_name: "Concurrent worker #{index}",
              idempotency_key: "spawn-cap-race-#{index}"
            }
          })
        end)
      end

    callers =
      for _ <- 1..2 do
        assert_receive {:past_cap_precheck, caller}, 5_000
        caller
      end

    Enum.each(callers, &send(&1, :continue))
    results = tasks |> Enum.map(&Task.await(&1, 10_000)) |> Enum.with_index(1)

    assert Enum.count(results, fn {result, _index} -> Map.has_key?(result, :session_key) end) == 1

    assert [{%{code: "cap_exceeded"}, rejected_index}] =
             Enum.reject(results, fn {result, _index} -> Map.has_key?(result, :session_key) end)

    assert Idempotency.get(
             ctx.db,
             "carla",
             "spawn",
             "spawn-cap-race-#{rejected_index}"
           ) == nil

    assert length(Org.list_for_user(ctx.db, "carla", false)) == 2
  end

  test "spawn serves a populated stale catalog while preserving its health", ctx do
    base_dir = role_test_base("spawn-stale-populated")
    Archetypes.load!(base_dir)

    start_supervised!(%{
      id: :spawn_stale_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    put_host_catalog("testhost", "claude", ["claude-fable-5"])
    stale_host_catalog("testhost", "claude")

    assert {[_entry], :stale} = ModelCatalog.get("testhost", "claude", ModelCatalog)

    assert {:ok, %{health: :stale}} =
             ModelCatalog.route("testhost", "claude", Model.new("claude-fable-5"))

    spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["spawn"]

    assert %{session_key: session_key} =
             spawn.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Stale catalog builder",
                 handle: "stale-catalog-builder",
                 idempotency_key: "spawn-stale-catalog-builder"
               }
             })

    assert Org.get(ctx.db, session_key).model == Model.new("claude-fable-5")
  end

  test "registered fixture is selectable as the default spawn path and by tune", ctx do
    base_dir = role_test_base("fixture-default")
    auth_dir = Tightbeam.Homes.home_path(base_dir, "testhost", :fixture)
    adapter = Path.join([base_dir, "adapters", "node_modules", ".bin", "fixture-acp"])
    File.mkdir_p!(auth_dir)
    File.write!(Path.join(auth_dir, "fixture.json"), "fixture-token")
    File.mkdir_p!(Path.dirname(adapter))
    File.write!(adapter, "#!/bin/sh\n")
    File.chmod!(adapter, 0o755)
    Archetypes.load!(base_dir)
    candidate = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})

    ensure_global_registry()

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :fixture)
      |> Map.put(:default_model, Model.new("fixture-model"))

    handlers = Gateway.handlers(config)
    start_lane!(ctx.db, "k1")

    assert %{session_key: spawned_key} =
             handlers["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Fixture default",
                 idempotency_key: "fixture-default"
               }
             })

    assert %{
             harness: "fixture",
             provider: "fixture_provider",
             model: %Model{family: "fixture-model"}
           } = Org.get(ctx.db, spawned_key)

    assert %{ok: true, harness: "fixture", model: "fixture-model", effort: nil} =
             handlers["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{
                 setting: "set_harness",
                 harness: "fixture",
                 model: "fixture-model"
               }
             })

    assert %{harness: "fixture", provider: "fixture_provider"} = Org.get(ctx.db, "k1")

    fixture_home = Tightbeam.Homes.home_path(base_dir, "testhost", :fixture)

    assert File.read!(Path.join(fixture_home, "fixture.json")) == "fixture-token"
    assert {:ok, %{type: :regular}} = File.lstat(Path.join(fixture_home, "fixture.json"))
  end

  test "spawn and harness switch refuse disabled and unknown selections before writing", ctx do
    Application.put_env(:tightbeam, :registry_routes, true)
    previous = Application.fetch_env(:tightbeam, :enabled_dormant_harnesses)
    Application.put_env(:tightbeam, :enabled_dormant_harnesses, [])

    on_exit(fn ->
      case previous do
        {:ok, enabled} -> Application.put_env(:tightbeam, :enabled_dormant_harnesses, enabled)
        :error -> Application.delete_env(:tightbeam, :enabled_dormant_harnesses)
      end
    end)

    base_dir = role_test_base("spawn-disabled-harness")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    handlers = Gateway.handlers(config)
    default_handlers = Gateway.handlers(%{config | default_harness: :cursor})
    counts = spawn_creation_counts(ctx.db)
    before = Org.get(ctx.db, "k1")

    for {spawn, harness, expected} <- [
          {default_handlers["spawn"], nil, "cursor"},
          {handlers["spawn"], "cursor", "cursor"},
          {handlers["spawn"], "unregistered-harness", "unregistered-harness"}
        ] do
      params = %{
        display_name: "Unavailable harness",
        handle: "unavailable-harness",
        idempotency_key: "unavailable-harness"
      }

      params = if harness, do: Map.put(params, :harness, harness), else: params

      assert %{code: "unknown_harness", message: message} =
               spawn.(%{origin: "user:carla", session_key: nil, params: params})

      assert message == "unknown harness: #{expected}"
    end

    for harness <- ["cursor", "unregistered-harness"] do
      assert %{code: "unknown_harness"} =
               handlers["tune"].(%{
                 origin: "user:carla",
                 session_key: "k1",
                 params: %{setting: "set_harness", harness: harness}
               })
    end

    assert spawn_creation_counts(ctx.db) == counts
    assert Roles.get(ctx.db, "unavailable-harness") == nil
    assert Idempotency.get(ctx.db, "carla", "spawn", "unavailable-harness") == nil
    assert Org.get(ctx.db, "k1") == before
  end

  test "spawn staffing an item with no recorded delivery owner states it as an FYI", ctx do
    base_dir = role_test_base("spawn-staffing-fyi")
    auth_dir = Tightbeam.Homes.home_path(base_dir, "testhost", :fixture)
    adapter = Path.join([base_dir, "adapters", "node_modules", ".bin", "fixture-acp"])
    File.mkdir_p!(auth_dir)
    File.write!(Path.join(auth_dir, "fixture.json"), "fixture-token")
    File.mkdir_p!(Path.dirname(adapter))
    File.write!(adapter, "#!/bin/sh\n")
    File.chmod!(adapter, 0o755)
    Archetypes.load!(base_dir)
    candidate = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})
    ensure_global_registry()

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :fixture)
      |> Map.put(:default_model, Model.new("fixture-model"))

    handlers = Gateway.handlers(config)

    item =
      handlers["work-item-create"].(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        params: %{title: "Ownerless spawn staffing"}
      })

    line =
      "FYI: work item #{item.id} has no recorded delivery owner; " <>
        "decide for yourself whether that is acceptable"

    spawn_call = %{
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{
        display_name: "Ownerless staffing",
        idempotency_key: "spawn-staffing-fyi",
        work_item_id: item.id
      }
    }

    assert %{session_key: spawned_key, fyi: [^line]} = handlers["spawn"].(spawn_call)
    assert %{session_key: ^spawned_key, fyi: [^line]} = handlers["spawn"].(spawn_call)

    assert %{fyi: [^line]} = StateResources.query_session(ctx.db, spawned_key)

    assert [^line] =
             ctx.db
             |> StateResources.query_session(spawned_key)
             |> StateResources.session()
             |> Map.fetch!("fyi")

    inspected =
      handlers["inspect"].(%{origin: "user:carla", principal: {:user, "carla"}, params: %{}})

    assert %{fyi: [^line]} = Enum.find(inspected.sessions, &(&1.session_key == spawned_key))

    # A session spawned with no staffing fact carries an empty list on REST.
    assert %{session_key: plain_key} =
             plain =
             handlers["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{display_name: "Plain spawn", idempotency_key: "spawn-staffing-plain"}
             })

    refute Map.has_key?(plain, :fyi)
    assert %{fyi: []} = StateResources.query_session(ctx.db, plain_key)
  end

  test "a harness swap leaves a tombstone ABOVE its own barrier", ctx do
    base_dir = role_test_base("swap-tombstone")
    auth_dir = Tightbeam.Homes.home_path(base_dir, "testhost", :codex)
    File.mkdir_p!(auth_dir)
    File.write!(Path.join(auth_dir, "auth.json"), "test-token")
    learn_engineering_identity!(base_dir)
    candidate = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})

    start_supervised!(%{
      id: :swap_tombstone_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    handlers = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))

    Org.create(ctx.db, %{
      session_key: "swapme",
      display_name: "Swap me",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "agentic-engineering.coder",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("before-model")
    })

    start_lane!(ctx.db, "swapme")

    start_supervised!({Tightbeam.Firehose.Hub, name: Tightbeam.Firehose.Hub})

    # Real prior conversation, so the barrier has something to bury.
    for body <- ["REPLAY_SENTINEL_ONE", "REPLAY_SENTINEL_TWO"] do
      Projection.append(ctx.db, %{
        session_key: "swapme",
        role: "user",
        sender: "user:carla",
        content: body
      })
    end

    :ok =
      Tightbeam.Firehose.Hub.register(Tightbeam.Firehose.Hub, self(), %{
        mode: :subscribed,
        db: ctx.db,
        user_id: "carla",
        is_admin: false
      })

    :ok =
      Tightbeam.Firehose.Hub.subscribe(Tightbeam.Firehose.Hub, self(), "swapme", %{
        "classes" => ["session.", "transition.recorded", "message.created"],
        "sessionKey" => "swapme"
      })

    assert %{ok: true} =
             handlers["tune"].(%{
               origin: "user:carla",
               session_key: "swapme",
               params: %{setting: "set_harness", harness: "codex", model: "gpt-5.6-sol"}
             })

    assert_receive {:firehose_notice,
                    %{
                      "class" => "session.harness_changed",
                      "payload" => harness_changed
                    }}

    :ok = Tightbeam.Firehose.Hub.delivered(Tightbeam.Firehose.Hub, self())

    assert_receive {:firehose_notice, %{"class" => "transition.recorded"} = message_notice}
    assert_message_notice_matches_rest!(ctx.db, message_notice)
    assert message_notice["payload"]["marker"]["kind"] == "harness-switch"

    assert harness_changed["clearedThroughSeq"] == Org.get(ctx.db, "swapme").cleared_through_seq

    :ok = Tightbeam.Firehose.Hub.delivered(Tightbeam.Firehose.Hub, self())
    :sys.get_state(Tightbeam.Firehose.Hub)
    refute_receive {:firehose_notice, %{"class" => "session.harness_changed"}}, 0
    refute_receive {:firehose_notice, %{"class" => "session.updated"}}, 0
    refute_receive {:firehose_notice, %{"class" => "transition.recorded"}}, 0
    refute_receive {:firehose_notice, %{"class" => "message.created"}}, 0

    rest_opts =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.merge(%{
        handlers: handlers,
        cli_token: "tbc_gateway_test",
        firehose_hub: Tightbeam.Firehose.Hub,
        model_catalog: Tightbeam.ModelCatalog.get(),
        session_status: fn _ -> nil end
      })
      |> Map.to_list()

    rest =
      Plug.Test.conn(:get, "/api/sessions/swapme")
      |> Plug.Conn.put_req_header(
        "authorization",
        "Bearer #{Org.get(ctx.db, "swapme").cli_token}"
      )
      |> Tightbeam.Wire.Router.call(Tightbeam.Wire.Router.init(rest_opts))

    assert rest.status == 200, rest.resp_body
    assert JSON.decode!(rest.resp_body)["item"] == harness_changed

    assert_receive {:candidate_guidance, "candidate-1", guidance}

    assert guidance =~
             "tightbeam transcript --session \"swapme\" --limit 50 --no-notices --format text"

    assert guidance =~ "Do not replay or inject earlier messages"
    assert guidance =~ "Cross-harness handoff from durable session records"
    assert guidance =~ "REPLAY_SENTINEL_ONE"
    assert guidance =~ "REPLAY_SENTINEL_TWO"

    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), Org.get(ctx.db, "swapme"))

    assert File.read!(Path.join(cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md"))

    refute guidance =~ "[engine swap]"

    barrier = Org.get(ctx.db, "swapme").cleared_through_seq
    visible = Projection.list_after(ctx.db, "swapme", nil, 50, barrier)

    # THE PROPERTY, and the one worth proving rather than assuming: a tombstone
    # buried by the barrier it explains would be the joke version of this fix.
    assert [tombstone] = visible,
           "the swap must leave exactly the tombstone visible, got #{inspect(visible)}"

    assert tombstone.seq > barrier
    assert tombstone.sender == "process:tightbeam"
    assert tombstone.message_type == "marker"

    assert tombstone.marker == %{
             kind: "harness-switch",
             from: "claude (before-model)",
             to: "codex (gpt-5.6-sol)"
           }

    # It names both harnesses and explains what carries across the switch.
    assert tombstone.content =~ "[engine swap]"
    assert tombstone.content =~ "claude (before-model)"
    assert tombstone.content =~ "codex (gpt-5.6-sol)"
    assert tombstone.content =~ "The Tightbeam session and its assignments continue"
    assert tombstone.content =~ "supplies a handoff"

    # And the buried rows really are retained, not deleted — the marker's claim
    # has to be true, not merely reassuring.
    {:ok, [[total]]} =
      DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE sessionKey = ?1", ["swapme"])

    assert total == 3, "the two earlier rows must still exist beneath the barrier"
  end

  test "enabled switch context is captured atomically and bound once to the first destination prompt",
       ctx do
    base_dir = role_test_base("swap-context")
    host = Placement.local_host_name()
    auth_dir = Tightbeam.Homes.home_path(base_dir, host, :codex)
    File.mkdir_p!(auth_dir)
    File.write!(Path.join(auth_dir, "auth.json"), "test-token")
    learn_engineering_identity!(base_dir)
    candidate = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})

    start_supervised!(%{
      id: :swap_context_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    Archetypes.load!(base_dir)
    put_host_catalog(host, "codex", [])

    put_host_catalog_entry(host, "codex", %{
      family: "gpt-5.6-sol",
      efforts: ["medium"],
      max_input_tokens: 272_000,
      provider: :openai
    })

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:harness_switch_context_enabled, true)
      |> Map.put(
        :harness_switch_context,
        Application.fetch_env!(:tightbeam, :harness_switch_context)
      )

    assert :ok =
             DB.execute(
               ctx.db,
               "INSERT OR IGNORE INTO users (userId,isAdmin,createdAt) VALUES ('context-owner',0,1)"
             )

    Org.create(ctx.db, %{
      session_key: "swap-context",
      display_name: "Context switch",
      owner_user_id: "context-owner",
      origin: "user:context-owner",
      archetype: "agentic-engineering.coder",
      host: host,
      harness: "claude",
      provider: "anthropic",
      model: Model.new("before-model")
    })

    Org.set_identity_revision(ctx.db, "swap-context", Tightbeam.Identity.live_revision!(base_dir))

    {source_seq, source_message} =
      enqueue_gateway_prompt!(
        ctx.db,
        "swap-context",
        "user:context-owner",
        "WID19B_CAPTURED=keep-once"
      )

    assert {:ok, source_turn} = Ledger.claim_next(ctx.db, "swap-context", "source-fixture")
    assert source_turn.seq == source_seq

    assert :ok =
             Ledger.finish(ctx.db, source_turn.seq, "delivered", nil,
               owner_lease: source_turn.owner_lease
             )

    start_lane!(ctx.db, "swap-context")
    before = Org.get(ctx.db, "swap-context")
    handlers = Gateway.handlers(config)

    assert %{
             ok: true,
             harness: "codex",
             model: "gpt-5.6-sol",
             engine_context: "reset",
             conversation_handoff: "first_turn"
           } =
             handlers["tune"].(%{
               origin: "user:context-owner",
               session_key: "swap-context",
               params: %{setting: "set_harness", harness: "codex", model: "gpt-5.6-sol"}
             })

    assert_receive {:candidate_guidance, "candidate-1", guidance}
    refute guidance =~ "WID19B_CAPTURED=keep-once"

    after_switch = Org.get(ctx.db, "swap-context")
    assert after_switch.cleared_through_seq == before.cleared_through_seq

    assert {:ok,
            [
              [
                "claude",
                "before-model",
                "codex",
                "gpt-5.6-sol",
                processed_json,
                "[]",
                payload_evidence_json,
                "pending"
              ]
            ]} =
             DB.query(
               ctx.db,
               """
               SELECT sourceHarness,sourceModel,destinationHarness,destinationModel,
                      processedMessageIds,pendingMessageIds,destinationPayloadEvidence,state
               FROM harness_switch_contexts WHERE sessionKey='swap-context'
               """
             )

    assert JSON.decode!(processed_json) == [source_message.id]

    destination_payload_evidence = JSON.decode!(payload_evidence_json)
    destination_cwd = Placement.holder_workdir(config, after_switch)

    expected_identity_bytes =
      byte_size(guidance) +
        byte_size(
          JSON.encode!(%{
            _meta: Tightbeam.Harness.Codex.session_config(%{cwd: destination_cwd}, guidance).meta
          })
        )

    expected_tool_bytes =
      byte_size(JSON.encode!(Gateway.mcp_servers_for_archetype("coder")))

    assert destination_payload_evidence["identity_tokens_upper"] == expected_identity_bytes
    assert destination_payload_evidence["tool_definition_tokens_upper"] == expected_tool_bytes

    visible =
      Projection.list_after(ctx.db, "swap-context", nil, 50, before.cleared_through_seq)

    assert Enum.any?(visible, &(&1.id == source_message.id))
    assert Enum.any?(visible, &(&1.marker && &1.marker.kind == "harness-switch"))

    {destination_seq, _destination_message} =
      enqueue_gateway_prompt!(
        ctx.db,
        "swap-context",
        "user:context-owner",
        "WID19B_CURRENT=verbatim"
      )

    assert {:ok, destination_turn} =
             Ledger.claim_next(ctx.db, "swap-context", "destination-fixture")

    assert destination_turn.seq == destination_seq
    destination_turn = Map.put(destination_turn, :session_key, "swap-context")

    destination_config =
      config
      |> Map.put(:base_dir, base_dir)
      |> Map.put(:model_catalog, Tightbeam.ModelCatalog)

    outbound_content = [
      %{type: "text", text: "WID19B_CURRENT=verbatim\n\nimage [image bytes]"},
      %{type: "image", data: "fixture-image-data", mimeType: "image/png"}
    ]

    assert {:ok, prepared} =
             HarnessSwitchContext.prepare_turn(
               ctx.db,
               destination_turn,
               Org.get(ctx.db, "swap-context"),
               %{content: outbound_content, attempts: []},
               destination_config
             )

    assert [
             %{type: "text", text: historical_and_current},
             image_block
           ] = prepared.prompt

    assert {:ok, [[persisted_turn_prompt]]} =
             DB.query(ctx.db, "SELECT prompt FROM turns WHERE seq=?1", [destination_turn.seq])

    assert persisted_turn_prompt == destination_turn.prompt

    assert historical_and_current =~ "## Historical working context"
    assert historical_and_current =~ "WID19B_CAPTURED=keep-once"
    assert length(Regex.scan(~r/WID19B_CAPTURED=keep-once/, historical_and_current)) == 1
    assert historical_and_current =~ "## Current input (verbatim; this turn only)"
    assert historical_and_current =~ "WID19B_CURRENT=verbatim"
    assert image_block == Enum.at(outbound_content, 1)

    assert {:ok, [["bound", "fit_no_call"]]} =
             DB.query(
               ctx.db,
               "SELECT state,handoffOutcome FROM harness_switch_contexts WHERE sessionKey='swap-context'"
             )

    assert {:ok, [[budget_evidence_json]]} =
             DB.query(
               ctx.db,
               "SELECT budgetEvidence FROM harness_switch_contexts WHERE sessionKey='swap-context'"
             )

    budget_evidence = JSON.decode!(budget_evidence_json)
    assert budget_evidence["identity_tokens_upper"] == expected_identity_bytes
    assert budget_evidence["tool_definition_tokens_upper"] == expected_tool_bytes
    assert budget_evidence["reserve_tokens"] == 16_384

    assert {:ok, retry_prompt} =
             HarnessSwitchContext.prepare_turn(
               ctx.db,
               destination_turn,
               Org.get(ctx.db, "swap-context"),
               "recomputed current text must not replace the durable bind",
               destination_config
             )

    assert retry_prompt.prompt == prepared.prompt
  end

  test "a failure between the barrier and its tombstone rolls BOTH back", ctx do
    base_dir = role_test_base("swap-atomic")
    auth_dir = Tightbeam.Homes.home_path(base_dir, "testhost", :fixture)
    adapter = Path.join([base_dir, "adapters", "node_modules", ".bin", "fixture-acp"])
    File.mkdir_p!(auth_dir)
    File.write!(Path.join(auth_dir, "fixture.json"), "fixture-token")
    File.mkdir_p!(Path.dirname(adapter))
    File.write!(adapter, "#!/bin/sh\n")
    File.chmod!(adapter, 0o755)
    Archetypes.load!(base_dir)
    candidate = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})

    start_supervised!(%{
      id: :swap_atomic_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    handlers = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))

    Org.create(ctx.db, %{
      session_key: "atomic",
      display_name: "Atomic",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("before-model")
    })

    start_lane!(ctx.db, "atomic")

    for body <- ["first", "second"] do
      Projection.append(ctx.db, %{
        session_key: "atomic",
        role: "user",
        sender: "user:carla",
        content: body
      })
    end

    before_barrier = Org.get(ctx.db, "atomic").cleared_through_seq

    # Fail INSIDE the transaction, after the barrier write and before the marker
    # append — the exact window this change closes. Same probe idiom as
    # `on_work_item_interlock`, which drives a concurrent disposition between an
    # assignment's two checks.
    result =
      handlers["tune"].(%{
        origin: "user:carla",
        session_key: "atomic",
        on_swap_interlock: fn _txn -> raise "crash between the barrier and its marker" end,
        params: %{setting: "set_harness", harness: "fixture", model: "fixture-model"}
      })

    # The verb fails rather than reporting a swap that did not fully happen.
    refute match?(%{ok: true}, result)

    # THE PROPERTY: the barrier is UNMOVED, not moved-with-no-marker.
    assert Org.get(ctx.db, "atomic").cleared_through_seq == before_barrier,
           "the barrier moved without its tombstone — the crash window is still open"

    # And the conversation is still visible: nothing was buried by a swap that
    # never completed.
    visible = Projection.list_after(ctx.db, "atomic", nil, 50, before_barrier)
    assert Enum.map(visible, & &1.content) == ["first", "second"]
    refute Enum.any?(visible, &(&1.content =~ "[engine swap]"))
  end

  test "spawn admits only its matching reserved remedy principal", ctx do
    base_dir = role_test_base("remedy-spawn")
    Archetypes.load!(base_dir)

    start_supervised!(%{
      id: :remedy_spawn_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["spawn"]

    created =
      spawn.(%{
        verb: "spawn",
        origin: "remedy:hire-reviewer",
        principal: {:remedy, %{statute: "hire-reviewer", action: "spawn", owner: "carla"}},
        session_key: nil,
        params: %{
          display_name: "Remedy Reviewer",
          handle: "remedy-reviewer",
          idempotency_key: "rail-dispatch:hire-reviewer:subject:1"
        }
      })

    assert is_binary(created.session_key)
    assert Org.get(ctx.db, created.session_key).owner_user_id == "carla"

    assert %{code: "unknown_caller"} =
             spawn.(%{
               verb: "spawn",
               origin: "remedy:wrong-action",
               principal: {:remedy, %{statute: "wrong-action", action: "wake", owner: "carla"}},
               session_key: nil,
               params: %{
                 display_name: "Rejected",
                 idempotency_key: "rail-dispatch:wrong-action:subject:1"
               }
             })
  end

  test "holder prod config reports persisted, environment, and built-in values", ctx do
    Application.put_env(:tightbeam, :holder_prod_hourly_cap, 24)

    on_exit(fn ->
      Application.delete_env(:tightbeam, :holder_prod_hourly_cap)
      Application.delete_env(:tightbeam, :holder_prod_report_only)
      Application.delete_env(:tightbeam, :holder_prod_mode)
    end)

    base_dir = role_test_base("holder-prod-config")
    handlers = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))
    config = handlers["config"]

    run = fn params -> config.(%{origin: "user:carla", params: params}) end

    assert %{value: "off", source: "default"} =
             run.(%{action: "get", setting: "holder-prod-mode"})

    Application.put_env(:tightbeam, :holder_prod_report_only, false)

    assert %{value: "off", source: "default"} =
             run.(%{action: "get", setting: "holder-prod-mode"})

    Application.put_env(:tightbeam, :holder_prod_report_only, true)
    Application.put_env(:tightbeam, :holder_prod_mode, "sending")

    assert %{value: "sending", source: "environment"} =
             run.(%{action: "get", setting: "holder-prod-mode"})

    Application.delete_env(:tightbeam, :holder_prod_mode)

    for {key, boot_value, source, new_value} <- [
          {"holder-prod-hourly-cap", 24, "environment", 8},
          {"holder-prod-mode", "report-only", "environment", "off"},
          {"holder-prod-quiet-minutes", 30, "default", 45}
        ] do
      assert %{setting: ^key, value: ^boot_value, source: ^source} =
               run.(%{action: "get", setting: key})

      assert %{code: "invalid"} =
               run.(%{action: "set", setting: key, value: 0})

      assert %{setting: ^key, value: ^new_value, source: "persisted", changed: true} =
               run.(%{action: "set", setting: key, value: new_value})

      assert %{setting: ^key, value: ^new_value, source: "persisted"} =
               run.(%{action: "get", setting: key})

      assert %{changed: false} =
               run.(%{action: "set", setting: key, value: new_value})

      assert Org.get_setting(ctx.db, key) == to_string(new_value)
    end
  end

  test "config validates, persists, and controls only omitted spawn archetypes", ctx do
    base_dir = role_test_base("default-archetype")
    manifests = Path.join([base_dir, "identity", "archetypes"])
    File.mkdir_p!(manifests)

    File.write!(Path.join(manifests, "coder.toml"), """
    name = "coder"
    """)

    Archetypes.load!(base_dir)

    case ConnRegistry.start_link(name: Tightbeam.ConnRegistry) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    handlers = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))
    config = handlers["config"]
    spawn = handlers["spawn"]

    assert %{setting: "default-archetype", value: "default"} =
             config.(%{
               origin: "user:carla",
               params: %{action: "get", setting: "default-archetype"}
             })

    fallback =
      spawn.(%{
        origin: "user:carla",
        session_key: nil,
        params: %{display_name: "Fallback", idempotency_key: "spawn-fallback"}
      })

    assert Org.get(ctx.db, fallback.session_key).archetype == "default"
    assert fallback.requested.model == Org.get(ctx.db, fallback.session_key).model.family

    assert fallback.running_status ==
             "not reported by #{Org.get(ctx.db, fallback.session_key).harness}"

    assert %{
             session_key: replayed_key,
             requested: replayed_request,
             running_status: replayed_status
           } =
             spawn.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{display_name: "Fallback", idempotency_key: "spawn-fallback"}
             })

    assert replayed_key == fallback.session_key
    assert replayed_request == fallback.requested
    assert replayed_status == fallback.running_status

    assert %{code: "unknown_archetype", message: "unknown archetype: missing"} =
             config.(%{
               origin: "user:carla",
               params: %{action: "set", setting: "default-archetype", value: "missing"}
             })

    assert Org.get_setting(ctx.db, "default-archetype") == nil

    assert %{setting: "default-archetype", value: "coder"} =
             config.(%{
               origin: "user:carla",
               params: %{action: "set", setting: "default-archetype", value: "coder"}
             })

    assert Org.get_setting(ctx.db, "default-archetype") == "coder"

    configured =
      spawn.(%{
        origin: "user:carla",
        session_key: nil,
        params: %{display_name: "Configured", idempotency_key: "spawn-configured"}
      })

    assert Org.get(ctx.db, configured.session_key).archetype == "coder"

    explicit =
      spawn.(%{
        origin: "user:carla",
        session_key: nil,
        params: %{
          display_name: "Explicit",
          archetype: "default",
          idempotency_key: "spawn-explicit"
        }
      })

    assert Org.get(ctx.db, explicit.session_key).archetype == "default"

    assert %{code: "forbidden", message: "admin required"} =
             config.(%{
               origin: "user:not-admin",
               params: %{action: "set", setting: "default-archetype", value: "default"}
             })

    assert Org.get_setting(ctx.db, "default-archetype") == "coder"

    assert %{setting: "default-priority", value: 4} =
             config.(%{
               origin: "user:carla",
               params: %{action: "get", setting: "default-priority"}
             })

    assert %{code: "invalid_priority"} =
             config.(%{
               origin: "user:carla",
               params: %{action: "set", setting: "default-priority", value: 9}
             })

    assert %{code: "forbidden", message: "admin required"} =
             config.(%{
               origin: "user:not-admin",
               params: %{action: "set", setting: "default-priority", value: 6}
             })

    assert %{setting: "default-priority", value: 6, changed: true} =
             config.(%{
               origin: "user:carla",
               params: %{action: "set", setting: "default-priority", value: 6}
             })

    assert Org.get_setting(ctx.db, "default-priority") == "6"
  end

  test "enabling automatic account switching returns a non-blocking warning for each harness",
       ctx do
    base_dir = role_test_base("account-switching-warning")
    base_config = gateway_config(base_dir, ctx.db, 0)
    :ok = Tightbeam.Schema.ensure_all(ctx.db, provider_accounts_enabled: true)
    config = Gateway.handlers(Map.put(base_config, :provider_accounts_enabled, true))["config"]

    actor = "account-switching-fixture-admin"
    Devices.add_user(ctx.db, actor, true)

    hub = Tightbeam.Firehose.Hub
    start_supervised!({hub, name: hub})

    :ok =
      hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: actor, is_admin: true})

    call = fn action, params ->
      config.(%{
        origin: "user:#{actor}",
        params: Map.merge(%{action: action, setting: "account-switching"}, params)
      })
    end

    disabled_config =
      Gateway.handlers(Map.put(base_config, :provider_accounts_enabled, false))["config"]

    assert %{code: "provider_accounts_disabled"} =
             disabled_config.(%{
               origin: "user:#{actor}",
               params: %{action: "set", setting: "account-switching", value: "on"}
             })

    assert Org.get_setting(ctx.db, "account-switching:claude") == nil
    assert Org.get_setting(ctx.db, "account-switching:codex") == nil

    assert %{value: %{"claude" => "off", "codex" => "off"}} = call.("get", %{})

    assert %{
             value: %{"claude" => "on", "codex" => "on"},
             warnings: [
               %{code: "provider_agreement", message: claude},
               %{code: "provider_agreement", message: codex}
             ]
           } = call.("set", %{value: "on"})

    assert_receive {:firehose_notice,
                    %{
                      "class" => "config.updated",
                      "payload" => %{"key" => "account-switching:claude", "value" => "on"}
                    }}

    :ok = hub.delivered(hub, self())

    assert_receive {:firehose_notice,
                    %{
                      "class" => "config.updated",
                      "payload" => %{"key" => "account-switching:codex", "value" => "on"}
                    }}

    :ok = hub.delivered(hub, self())

    assert claude =~ "agreement with the Claude provider"
    assert codex =~ "agreement with the Codex provider"
    assert claude =~ "switching between accounts"
    assert codex =~ "switching between accounts"
    refute Map.has_key?(call.("set", %{value: "on"}), :warnings)

    assert %{value: %{"claude" => "off"}} =
             disabled =
             call.("set", %{value: "off", harness: "claude"})

    refute Map.has_key?(disabled, :warnings)
    assert %{value: %{"claude" => "off", "codex" => "on"}} = call.("get", %{})
  end

  test "spawn readiness denial creates no session, role, or idempotency row", ctx do
    base_dir = role_test_base("spawn-unready", false)
    Archetypes.load!(base_dir)
    spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["spawn"]
    {:ok, [[before_count]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM sessions")

    result =
      spawn.(%{
        origin: "user:carla",
        session_key: nil,
        params: %{
          display_name: "Unready",
          handle: "unready",
          idempotency_key: "spawn-unready"
        }
      })

    assert %{code: "placement_denied", detail: %{code: "host_unready"}, message: message} = result
    assert message =~ "Tightbeam has no credential for anthropic on testhost"
    assert {:ok, [[^before_count]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM sessions")
    assert Roles.get(ctx.db, "unready") == nil
    assert Idempotency.get(ctx.db, "carla", "spawn", "spawn-unready") == nil
  end

  test "Pi spawn validates the selected catalog provider independently", ctx do
    base_dir = role_test_base("spawn-pi-selected-provider", false)
    Archetypes.load!(base_dir)

    put_host_catalog("testhost", "pi", [
      {"spark/qwen3.5-35b", [], :local_openai}
    ])

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :pi)
      |> Map.put(:default_model, Model.new("spark/qwen3.5-35b"))
      |> Map.put(:credential_status, fn
        :local_openai, "testhost" -> {:needs_onboarding, :missing}
        :opencode_go, "testhost" -> raise "unrelated OpenCode credential was consulted"
      end)

    assert %{
             code: "placement_denied",
             detail: %{code: "needs_onboarding"},
             message: message
           } =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Spark selected provider",
                 idempotency_key: "spawn-pi-selected-provider"
               }
             })

    assert message =~ "local_openai"
    refute message =~ "opencode_go"
  end

  test "Pi spawn records the exact named provider selected for readiness", ctx do
    Application.put_env(:tightbeam, :registry_routes, true)
    ensure_global_registry()
    base_dir = placement_test_base("spawn-pi-named-provider", ["testhost-b"])

    register_hosts(ctx.db, %{
      "testhost-b" => %{ssh: "testhost-b", base_dir: "/srv/testhost-b", cli_bin: nil}
    })

    adapter = Tightbeam.Harness.Pi
    parent = self()

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.merge(%{
        default_harness: :pi,
        credential_status: fn :local_openai, "testhost-b" -> :onboarded end,
        sh: fn command ->
          script = Enum.join(command, " ")

          cond do
            String.contains?(script, "/#{adapter.install_package()}/package.json") ->
              {JSON.encode!(%{"version" => adapter.adapter_version()}), 0}

            String.contains?(script, "__TIGHTBEAM_API_KEY_ABSENT__") ->
              if String.contains?(script, "/ember.json") do
                {~s({"name":"ember","type":"local-openai","endpoint":"https://example.invalid/v1"}) <>
                   "\n__TIGHTBEAM_API_KEY_ABSENT__\n", 0}
              else
                {"", 65}
              end

            String.contains?(script, "/pi-local/providers/") ->
              send(parent, {:named_credential, script})
              {"", 0}

            true ->
              {"", 0}
          end
        end
      })

    for name <- ["spark", "ember"] do
      model = Model.new("#{name}/fixture-model")
      inventory = if name == "spark", do: [{model.family, [], :local_openai}], else: []
      put_host_catalog("testhost-b", "pi", inventory)
      spawn = Gateway.handlers(%{config | default_model: model})["spawn"]

      assert %{session_key: key} =
               spawn.(%{
                 origin: "user:carla",
                 session_key: nil,
                 params: %{display_name: "Named route #{name}", idempotency_key: "named-#{name}"}
               })

      assert %{harness: "pi", provider: "local_openai", model: ^model, host: "testhost-b"} =
               Org.get(ctx.db, key)

      assert_received {:named_credential, script}
      assert script =~ "/#{name}.json"
    end
  end

  test "without registry routes a Pi local endpoint spawn records the adapter default provider",
       ctx do
    ensure_global_registry()
    base_dir = placement_test_base("spawn-pi-legacy-provider", ["testhost-b"])

    register_hosts(ctx.db, %{
      "testhost-b" => %{ssh: "testhost-b", base_dir: "/srv/testhost-b", cli_bin: nil}
    })

    adapter = Tightbeam.Harness.Pi
    parent = self()
    model = Model.new("spark/fixture-model")
    put_host_catalog("testhost-b", "pi", [{model.family, [], :local_openai}])

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.merge(%{
        default_harness: :pi,
        default_model: model,
        credential_status: fn :local_openai, "testhost-b" -> :onboarded end,
        sh: fn command ->
          script = Enum.join(command, " ")

          cond do
            String.contains?(script, "/#{adapter.install_package()}/package.json") ->
              {JSON.encode!(%{"version" => adapter.adapter_version()}), 0}

            String.contains?(script, "/pi-local/providers/") ->
              send(parent, {:named_credential, script})
              {"", 0}

            true ->
              {"", 0}
          end
        end
      })

    assert %{session_key: key} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{display_name: "Legacy named route", idempotency_key: "legacy-named"}
             })

    assert %{harness: "pi", provider: "opencode_go", model: ^model, host: "testhost-b"} =
             Org.get(ctx.db, key)

    assert_received {:named_credential, script}
    assert script =~ "/spark.json"
  end

  test "invalid catalog provider refuses spawn, switch and retune before mutation", ctx do
    Application.put_env(:tightbeam, :registry_routes, true)
    base_dir = role_test_base("invalid-provider-pair")
    Archetypes.load!(base_dir)

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:credential_status, fn _ -> flunk("invalid route reached credentials") end)

    handlers = Gateway.handlers(config)
    counts = spawn_creation_counts(ctx.db)
    before = Org.get(ctx.db, "k1")

    for provider <- [:openai, :unknown_fixture_provider] do
      put_host_catalog("testhost", "fixture", [{"fixture-model", [], provider}])

      assert %{detail: %{code: "invalid_provider"}} =
               handlers["spawn"].(%{
                 origin: "user:carla",
                 session_key: nil,
                 params: %{
                   harness: "fixture",
                   model: "fixture-model",
                   display_name: "Invalid pair",
                   idempotency_key: "invalid-provider-pair"
                 }
               })

      assert %{code: "invalid_provider"} =
               handlers["tune"].(%{
                 origin: "user:carla",
                 session_key: "k1",
                 params: %{setting: "set_harness", harness: "fixture", model: "fixture-model"}
               })

      put_host_catalog("testhost", "claude", [{"claude-other", [], provider}])

      assert %{code: "invalid_provider"} =
               handlers["tune"].(%{
                 origin: "user:carla",
                 session_key: "k1",
                 params: %{setting: "set_model", model: "claude-other"}
               })
    end

    assert spawn_creation_counts(ctx.db) == counts
    assert Idempotency.get(ctx.db, "carla", "spawn", "invalid-provider-pair") == nil
    assert Org.get(ctx.db, "k1") == before
    assert Tightbeam.RuntimeChanges.pending(ctx.db, "k1") == []
  end

  test "a queued switch with a wrong or unknown provider leaves its source untouched", ctx do
    Application.put_env(:tightbeam, :registry_routes, true)
    base_dir = role_test_base("invalid-queued-provider")
    config = gateway_config(base_dir, ctx.db, 0)
    before = Org.get(ctx.db, "k1")
    counts = spawn_creation_counts(ctx.db)

    for provider <- ["anthropic", "unregistered-provider"] do
      assert %{change_id: id} =
               Tightbeam.RuntimeChanges.enqueue(ctx.db, "k1", %{
                 harness: "codex",
                 provider: provider,
                 model: %{family: "gpt-5.6-sol", effort: "medium"},
                 origin: "user:carla"
               })

      assert :ok = Gateway.apply_pending_runtime_changes(config, ctx.db, "k1")

      assert %{changeId: ^id, state: "failed", result: %{"code" => "invalid_provider"}} =
               ctx.db |> Tightbeam.RuntimeChanges.status("k1") |> List.last()
    end

    assert Org.get(ctx.db, "k1") == before
    assert spawn_creation_counts(ctx.db) == counts
  end

  test "a credential refusal keeps the reason that chose its remedy sentence", ctx do
    base_dir = role_test_base("spawn-pi-unsupported-detail", false)
    Archetypes.load!(base_dir)

    put_host_catalog("testhost", "pi", [
      {"spark/qwen3.5-35b", [], :local_openai}
    ])

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :pi)
      |> Map.put(:default_model, Model.new("spark/qwen3.5-35b"))
      |> Map.put(:credential_status, fn
        :local_openai, "testhost" -> {:needs_onboarding, {:unsupported, :no_subscription}}
      end)

    assert %{
             code: "placement_denied",
             message: message,
             detail: %{code: "needs_onboarding", diagnostic: diagnostic}
           } =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Spark unsupported plan",
                 idempotency_key: "spawn-pi-unsupported-detail"
               }
             })

    # The sentence is unchanged; the check that said "unsupported" is now named.
    assert message =~ "no supported subscription"

    assert %{
             "kind" => "term",
             "operation" => "credential_status",
             "reason" => %{
               "$type" => "tuple",
               "items" => [
                 %{"$type" => "atom", "value" => "unsupported"},
                 %{"$type" => "atom", "value" => "no_subscription"}
               ]
             }
           } = diagnostic
  end

  test "spawn uses the next where host when the first cannot run the requested harness", ctx do
    base_dir = placement_test_base("later-eligible", ["testhost-d", "testhost-b"])
    ensure_global_registry()

    register_hosts(ctx.db, %{
      "testhost-d" => %{ssh: "testhost-d", base_dir: "/srv/testhost-d", cli_bin: nil},
      "testhost-b" => %{ssh: "testhost-b", base_dir: "/srv/testhost-b", cli_bin: nil}
    })

    await_host_catalog("testhost-b", "codex")

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :codex)
      |> Map.put(:default_model, Model.new("gpt-5.6-sol", effort: "medium"))
      |> Map.put(:credential_status, fn
        :openai, "testhost-d" -> {:needs_onboarding, :missing}
        :openai, "testhost-b" -> :onboarded
      end)
      |> Map.put(:sh, fn _command -> {"", 0} end)

    assert %{session_key: session_key} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Placed later",
                 idempotency_key: "spawn-later-eligible"
               }
             })

    assert Org.get(ctx.db, session_key).host == "testhost-b"
  end

  test "spawn uses the first ready where host despite a degraded catalog", ctx do
    base_dir = placement_test_base("later-catalog", ["testhost-d", "testhost-b"])
    ensure_global_registry()

    register_hosts(ctx.db, %{
      "testhost-d" => %{ssh: "testhost-d", base_dir: "/srv/testhost-d", cli_bin: nil},
      "testhost-b" => %{ssh: "testhost-b", base_dir: "/srv/testhost-b", cli_bin: nil}
    })

    await_host_catalog("testhost-d", "codex")
    await_host_catalog("testhost-b", "codex")
    degrade_host_catalog("testhost-d", "codex", :ssh_unreachable)

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :codex)
      |> Map.put(:default_model, Model.new("gpt-5.6-sol", effort: "medium"))
      |> Map.put(:credential_status, fn :openai, _host -> :onboarded end)
      |> Map.put(:sh, fn _command -> {"", 0} end)

    assert %{session_key: session_key} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Catalog placed later",
                 idempotency_key: "spawn-later-catalog"
               }
             })

    assert Org.get(ctx.db, session_key).host == "testhost-d"
  end

  test "spawn records one real redirect when an open exact key is skipped", ctx do
    base_dir = placement_test_base("terminal-redirect", ["testhost-d", "testhost-b"])
    ensure_global_registry()

    register_hosts(ctx.db, %{
      "testhost-d" => %{ssh: "testhost-d", base_dir: "/srv/testhost-d", cli_bin: nil},
      "testhost-b" => %{ssh: "testhost-b", base_dir: "/srv/testhost-b", cli_bin: nil}
    })

    await_host_catalog("testhost-b", "codex")

    assert {:opened, incident} =
             Tightbeam.TerminalCredentialFailure.open(ctx.db, %{
               host: "testhost-d",
               harness: "codex",
               provider: "openai",
               correlation_id: "gateway-terminal-redirect",
               source_kind: "catalog-final-401",
               principal: "process:tightbeam/model-catalog"
             })

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :codex)
      |> Map.put(:default_model, Model.new("gpt-5.6-sol", effort: "medium"))
      |> Map.put(:credential_status, fn
        :openai, "testhost-d" -> flunk("suppressed key must not read credential state")
        :openai, "testhost-b" -> :onboarded
      end)
      |> Map.put(:sh, fn _command -> {"", 0} end)

    spawn = Gateway.handlers(config)["spawn"]

    call = %{
      origin: "user:carla",
      session_key: nil,
      params: %{
        display_name: "Terminal redirect",
        idempotency_key: "spawn-terminal-redirect"
      }
    }

    assert %{session_key: session_key} = spawn.(call)
    assert Org.get(ctx.db, session_key).host == "testhost-b"
    assert %{session_key: ^session_key} = spawn.(call)

    assert {:ok, [["testhost-b", 1]]} =
             DB.query(
               ctx.db,
               "SELECT destinationHost,COUNT(*) FROM terminal_credential_redirects WHERE incidentId=?1 GROUP BY destinationHost",
               [incident.id]
             )
  end

  test "an explicit suppressed host refuses without probing or recording a redirect", ctx do
    base_dir = placement_test_base("terminal-explicit", ["testhost-d", "testhost-b"])
    ensure_global_registry()

    register_hosts(ctx.db, %{
      "testhost-d" => %{ssh: "testhost-d", base_dir: "/srv/testhost-d", cli_bin: nil},
      "testhost-b" => %{ssh: "testhost-b", base_dir: "/srv/testhost-b", cli_bin: nil}
    })

    assert {:opened, incident} =
             Tightbeam.TerminalCredentialFailure.open(ctx.db, %{
               host: "testhost-d",
               harness: "codex",
               provider: "openai",
               correlation_id: "gateway-terminal-explicit",
               source_kind: "catalog-final-401",
               principal: "process:tightbeam/model-catalog"
             })

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :codex)
      |> Map.put(:default_model, Model.new("gpt-5.6-sol", effort: "medium"))
      |> Map.put(:credential_status, fn
        :openai, "testhost-d" -> flunk("suppressed key must not read credential state")
      end)

    assert %{
             code: "placement_denied",
             detail: %{code: "terminal_credential_failure"},
             message: message
           } =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Terminal explicit refusal",
                 host: "testhost-d",
                 idempotency_key: "spawn-terminal-explicit"
               }
             })

    assert message =~ incident.id

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM terminal_credential_redirects WHERE incidentId=?1",
               [incident.id]
             )
  end

  test "spawn does not gate a named model on a degraded host catalog", ctx do
    base_dir = placement_test_base("catalog-causes", ["testhost-d", "testhost"])
    ensure_global_registry()

    register_hosts(ctx.db, %{
      "testhost-d" => %{ssh: "testhost-d", base_dir: "/srv/testhost-d", cli_bin: nil},
      "testhost" => %{ssh: "testhost", base_dir: "/srv/testhost", cli_bin: nil}
    })

    await_host_catalog("testhost-d", "codex")
    await_host_catalog("testhost", "codex")

    degrade_host_catalog(
      "testhost-d",
      "codex",
      {:empty_catalog_for_client_version, "0.145.0"}
    )

    degrade_host_catalog("testhost", "codex", {:needs_onboarding, :missing})

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :codex)
      |> Map.put(:default_model, Model.new("gpt-5.6-sol", effort: "medium"))
      |> Map.put(:credential_status, fn :openai, _host -> :onboarded end)
      |> Map.put(:sh, fn _command -> {"", 0} end)

    assert %{session_key: spawned} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Catalog nowhere",
                 idempotency_key: "spawn-catalog-nowhere"
               }
             })

    assert Org.get(ctx.db, spawned).host == "testhost-d"
    assert Org.get(ctx.db, spawned).model == Model.new("gpt-5.6-sol", effort: "medium")
  end

  test "spawn uses the next where host when the first fails live spinup", ctx do
    base_dir = placement_test_base("later-spinup", ["testhost-d", "testhost-b"])
    ensure_global_registry()

    register_hosts(ctx.db, %{
      "testhost-d" => %{ssh: "testhost-d", base_dir: "/srv/testhost-d", cli_bin: nil},
      "testhost-b" => %{ssh: "testhost-b", base_dir: "/srv/testhost-b", cli_bin: nil}
    })

    await_host_catalog("testhost-d", "codex")
    await_host_catalog("testhost-b", "codex")

    sh = fn command ->
      if List.last(command) == "true" and Enum.member?(command, "testhost-d") do
        {"ssh: connect to host testhost-d port 22: Connection refused", 255}
      else
        {"", 0}
      end
    end

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :codex)
      |> Map.put(:default_model, Model.new("gpt-5.6-sol", effort: "medium"))
      |> Map.put(:credential_status, fn :openai, _host -> :onboarded end)
      |> Map.put(:sh, sh)

    assert %{session_key: session_key} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Spinup placed later",
                 idempotency_key: "spawn-later-spinup"
               }
             })

    assert Org.get(ctx.db, session_key).host == "testhost-b"
  end

  test "spawn stops after the first ready where host and probes it once", ctx do
    base_dir = placement_test_base("first-ready-once", ["testhost-d", "testhost-b"])
    ensure_global_registry()

    register_hosts(ctx.db, %{
      "testhost-d" => %{ssh: "testhost-d", base_dir: "/srv/testhost-d", cli_bin: nil},
      "testhost-b" => %{ssh: "testhost-b", base_dir: "/srv/testhost-b", cli_bin: nil}
    })

    await_host_catalog("testhost-d", "codex")
    await_host_catalog("testhost-b", "codex")
    parent = self()

    sh = fn command ->
      if List.last(command) == "true" do
        host = Enum.find(["testhost-d", "testhost-b"], &Enum.member?(command, &1))
        send(parent, {:spinup_probe, host})
      end

      {"", 0}
    end

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :codex)
      |> Map.put(:default_model, Model.new("gpt-5.6-sol", effort: "medium"))
      |> Map.put(:credential_status, fn :openai, _host -> :onboarded end)
      |> Map.put(:sh, sh)

    assert %{session_key: session_key} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "First ready once",
                 idempotency_key: "spawn-first-ready-once"
               }
             })

    assert Org.get(ctx.db, session_key).host == "testhost-d"
    assert_receive {:spinup_probe, "testhost-d"}
    refute_receive {:spinup_probe, _host}
  end

  test "spawn acts on the routed answer from the candidate decision", ctx do
    base_dir = placement_test_base("one-route-answer", ["testhost-d", "testhost-b"])
    ensure_global_registry()

    register_hosts(ctx.db, %{
      "testhost-d" => %{ssh: "testhost-d", base_dir: "/srv/testhost-d", cli_bin: nil},
      "testhost-b" => %{ssh: "testhost-b", base_dir: "/srv/testhost-b", cli_bin: nil}
    })

    await_host_catalog("testhost-d", "codex")
    await_host_catalog("testhost-b", "codex")
    degraded = :atomics.new(1, [])

    sh = fn command ->
      if List.last(command) == "true" and Enum.member?(command, "testhost-d") and
           :atomics.compare_exchange(degraded, 1, 0, 1) == :ok do
        degrade_host_catalog("testhost-d", "codex", :catalog_refreshed)
      end

      {"", 0}
    end

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :codex)
      |> Map.put(:default_model, Model.new("gpt-5.6-sol", effort: "medium"))
      |> Map.put(:credential_status, fn :openai, _host -> :onboarded end)
      |> Map.put(:sh, sh)

    assert %{session_key: session_key} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "One route answer",
                 idempotency_key: "spawn-one-route-answer"
               }
             })

    assert Org.get(ctx.db, session_key).host == "testhost-d"
  end

  test "spawn refusal gives an unconfigured where host its assimilation remedy", ctx do
    base_dir = placement_test_base("missing-host-remedy", ["testhost-d"])

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :codex)
      |> Map.put(:default_model, Model.new("gpt-5.6-sol", effort: "medium"))

    assert %{code: "placement_denied", detail: %{code: "host_unready"}, message: message} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Missing host",
                 idempotency_key: "spawn-missing-host-remedy"
               }
             })

    assert message =~ "no host in archetype default's where can run codex"
    assert message =~ "testhost-d: host testhost-d is not configured"
    assert message =~ "tightbeam assimilate <ssh-dest> --name testhost-d"
  end

  test "spawn refusal names every where host, harness, cause, and remedy", ctx do
    base_dir = placement_test_base("all-ineligible", ["testhost-d", "testhost-b"])

    register_hosts(ctx.db, %{
      "testhost-d" => %{ssh: "testhost-d", base_dir: "/srv/testhost-d", cli_bin: nil},
      "testhost-b" => %{ssh: "testhost-b", base_dir: "/srv/testhost-b", cli_bin: nil}
    })

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:default_harness, :codex)
      |> Map.put(:default_model, Model.new("gpt-5.6-sol", effort: "medium"))
      |> Map.put(:credential_status, fn :openai, _host -> {:needs_onboarding, :missing} end)

    assert %{
             code: "placement_denied",
             detail: %{code: "host_unready"},
             message: message
           } =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Nowhere",
                 idempotency_key: "spawn-all-ineligible"
               }
             })

    assert message =~ "no host in archetype default's where can run codex"

    for {host, _base} <- [{"testhost-d", "/srv/testhost-d"}, {"testhost-b", "/srv/testhost-b"}] do
      assert message =~ "Tightbeam has no credential for openai on #{host}"
      assert message =~ "Run on #{host}: tightbeam onboard openai"
    end
  end

  test "spawn fails closed when a registered host has no credential server", ctx do
    machine = "credential-worker-missing"
    base_dir = move_test_base(ctx.db, "credential-server-missing", machine)

    {:ok, _entry} =
      Placement.register_host(ctx.db, machine, %{
        ssh: machine,
        base_dir: "/remote/tb"
      })

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.delete(:credential_status)

    assert GenServer.whereis(Credentials.server(machine)) == nil

    # r4.2: the `:credential_server_unavailable` transient ("could not ASK") must NOT be
    # misrouted into an onboard remedy — the shared credential_remedy function names retry.
    expected_message =
      "Tightbeam could not reach the credential server for anthropic on #{machine}. " <>
        "This is transient — retry shortly. Do not re-onboard; the credential may be fine."

    assert %{
             code: "placement_denied",
             detail: %{code: "needs_onboarding"},
             message: ^expected_message
           } =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "No credential owner",
                 host: machine,
                 idempotency_key: "spawn-no-credential-owner"
               }
             })
  end

  test "spawn reports an unavailable remote credential check without onboarding advice", ctx do
    machine = "credential-worker-timeout"
    base_dir = move_test_base(ctx.db, "credential-status-timeout", machine)

    {:ok, _entry} =
      Placement.register_host(ctx.db, machine, %{ssh: machine, base_dir: "/remote/tb"})

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:credential_status, fn :anthropic, ^machine ->
        {:unavailable, %{host: machine, provider: :anthropic, reason: :timeout}}
      end)

    assert %{code: "placement_denied", message: message} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Slow credential host",
                 host: machine,
                 idempotency_key: "spawn-slow-credential-host"
               }
             })

    assert message =~ "Credential status unavailable for anthropic on #{machine}"
    assert message =~ "host check timed out"
    refute message =~ "Run on #{machine}: tightbeam onboard"
  end

  @tag pr230_behavior_repair: true
  test "register-host supervises credentials and refuses spawn until onboarding", ctx do
    machine = "credential-worker-registration"
    base_dir = move_test_base(ctx.db, "credential-server-registration", machine)

    # The credential runner below is injected. Supply its executable discovery
    # prerequisite even on a test image without SSH; actual SSH is forbidden.
    probe_bin = Path.join(base_dir, "credential-probe-bin")
    File.mkdir_p!(probe_bin)
    probe_ssh = Path.join(probe_bin, "ssh")
    File.write!(probe_ssh, "#!/bin/sh\nprintf unexpected > \"$0.executed\"\nexit 64\n")
    File.chmod!(probe_ssh, 0o755)
    previous_path = System.fetch_env!("PATH")
    System.put_env("PATH", probe_bin <> ":" <> previous_path)
    on_exit(fn -> System.put_env("PATH", previous_path) end)

    File.write!(
      Path.join(base_dir, "gateway.json"),
      JSON.encode!(%{port: 11_373, cliToken: "tbc_org"})
    )

    Application.put_env(:tightbeam, :advertised_url, "http://gateway.example:11373")
    on_exit(fn -> Application.delete_env(:tightbeam, :advertised_url) end)
    parent = self()

    # Registration provisions the satellite's operator endpoint through the same
    # runner; only the credential probe is being failed here.
    runner = fn registration ->
      fn
        ["ssh" | _] = command ->
          if "mkdir" in command,
            do: {"", 0},
            else: credential_probe(parent, registration, command)

        ["rsync" | _] ->
          {"", 0}

        command ->
          credential_probe(parent, registration, command)
      end
    end

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.delete(:credential_status)
      |> Map.put(:sh, runner.(:initial))

    start_runtime_supervisor()
    handlers = Gateway.handlers(config)

    assert %{host: %{"host" => ^machine}} =
             handlers["register-host"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 name: machine,
                 ssh: machine,
                 base_dir: "/remote/tb"
               }
             })

    server = Credentials.server(machine)
    first_pid = GenServer.whereis(server)
    assert is_pid(first_pid)
    assert Credentials.status(:anthropic, server) == {:needs_onboarding, :missing}
    first_commands = collect_credential_commands(:initial, [])
    assert first_commands != []
    assert Enum.all?(first_commands, &(Enum.join(&1, " ") =~ "/remote/tb"))

    :ok = :sys.suspend(first_pid)

    try do
      reregister =
        Task.async(fn ->
          handlers["register-host"].(%{
            origin: "user:carla",
            session_key: nil,
            params: %{
              name: machine,
              ssh: machine,
              base_dir: "/remote/tb"
            }
          })
        end)

      # Two bounds, and the budget must sit between them. It must exceed a real
      # register-host round (DB write, host-registry read-modify-write, endpoint
      # staging) — measured in the hundreds of ms, but this box has taken 2s+ for
      # a single subprocess under load. And it must stay well under the 5s
      # GenServer.call default, because a re-registration that DID consult the
      # suspended server would block on exactly that call: a budget at or past 5s
      # would let the hang complete as a timeout and stop proving non-blocking.
      #
      # So the budget is pinned INSIDE a hard interval rather than measured: the
      # upper bound is a property of the code (the 5s call default), the lower is
      # the 2s+ subprocess this box has been seen to take. 2s sat on the lower
      # bound itself, which is the racing regime; 3.5s is the middle of the only
      # room the interval leaves. Widening past 5s would not be a safer budget,
      # it would be a different and weaker test.
      assert %{host: %{"host" => ^machine}} = Task.await(reregister, 3_500)
      assert GenServer.whereis(server) == first_pid
    after
      :ok = :sys.resume(first_pid)
    end

    replacement_handlers = Gateway.handlers(Map.put(config, :sh, runner.(:replacement)))

    assert %{host: %{"host" => ^machine}} =
             replacement_handlers["register-host"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 name: machine,
                 ssh: machine,
                 base_dir: "/remote/new-tb"
               }
             })

    second_pid = GenServer.whereis(server)
    assert is_pid(second_pid)
    refute second_pid == first_pid
    assert Credentials.status(:anthropic, server) == {:needs_onboarding, :missing}
    refute File.exists?(probe_ssh <> ".executed")
    second_commands = collect_credential_commands(:replacement, [])
    assert second_commands != []
    assert Enum.all?(second_commands, &(Enum.join(&1, " ") =~ "/remote/new-tb"))

    assert %{
             code: "placement_denied",
             detail: %{code: "needs_onboarding"},
             message: message
           } =
             handlers["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Fresh remote",
                 host: machine,
                 idempotency_key: "spawn-fresh-remote"
               }
             })

    assert message =~ "Tightbeam has no credential for anthropic on #{machine}"
    assert message =~ "normal CLI login"

    assert message =~
             "Run on #{machine}: tightbeam onboard anthropic"
  end

  test "host env verbs set, list, and unset one identity-attributed row with explicit timing",
       ctx do
    handlers = Gateway.handlers(%{db: ctx.db})
    host = Placement.local_host_name()

    set =
      handlers["host-env-set"].(%{
        origin: "user:carla",
        params: %{
          host: host,
          harness: "claude",
          name: "EXAMPLE_OVERLAY_VAR",
          value: "example"
        }
      })

    assert set.changed
    assert set.host_environment["host"] == host
    assert set.host_environment["harness"] == "claude"
    assert set.host_environment["name"] == "EXAMPLE_OVERLAY_VAR"
    assert set.host_environment["value"] == nil
    assert set.host_environment["valuePresent"]
    assert is_integer(set.host_environment["updatedAt"])
    assert set.host_environment["rowVersion"] == 1
    assert [stored] = Placement.env_overlays(ctx.db)
    assert stored.value == "example"
    assert stored.set_by == "user:carla"
    assert is_integer(stored.set_at)
    assert set.effect == "takes effect on next claude adapter start on #{host}"

    assert %{overlays: [listed]} =
             handlers["host-env-list"].(%{
               origin: "user:carla",
               params: %{host: host, harness: "claude"}
             })

    assert listed == set.host_environment

    assert %{
             host_environment: %{
               "host" => ^host,
               "harness" => "claude",
               "name" => "EXAMPLE_OVERLAY_VAR",
               "valuePresent" => false
             },
             changed: true,
             removed: true
           } =
             handlers["host-env-unset"].(%{
               origin: "user:carla",
               params: %{host: host, harness: "claude", name: "EXAMPLE_OVERLAY_VAR"}
             })

    assert %{overlays: [%{"value" => nil, "valuePresent" => false, "rowVersion" => 2}]} =
             handlers["host-env-list"].(%{origin: "user:carla", params: %{}})
  end

  test "host-env-set names every reserved and malformed boundary refusal", ctx do
    set = Gateway.handlers(%{db: ctx.db})["host-env-set"]
    host = Placement.local_host_name()

    declared_credentials =
      Tightbeam.Harness.all()
      |> Enum.flat_map(& &1.credential_env_vars())

    reserved_names =
      ([
         "TIGHTBEAM_EXAMPLE",
         "PATH",
         "CLAUDE_CONFIG_DIR",
         "CODEX_HOME",
         "GH_CONFIG_DIR",
         "TIGHTBEAM_URL"
       ] ++ declared_credentials)
      |> Enum.uniq()

    for name <- reserved_names do
      assert %{code: "reserved_env_name", message: message} =
               set.(%{
                 origin: "user:carla",
                 params: %{
                   host: host,
                   harness: "claude",
                   name: name,
                   value: "example"
                 }
               })

      assert message =~ "reserved_env_name rule"
      assert message =~ name
    end

    assert %{code: "reserved_env_name", message: github_message} =
             set.(%{
               origin: "user:carla",
               params: %{
                 host: host,
                 harness: "claude",
                 name: "GH_CONFIG_DIR",
                 value: "example"
               }
             })

    assert github_message =~ "tightbeam onboard github"

    assert %{code: "invalid_env_name", message: invalid_message} =
             set.(%{
               origin: "user:carla",
               params: %{
                 host: host,
                 harness: "claude",
                 name: "lowercase",
                 value: "example"
               }
             })

    assert invalid_message =~ "invalid_env_name rule"

    assert %{code: "unknown_host", message: host_message} =
             set.(%{
               origin: "user:carla",
               params: %{
                 host: "missing-host",
                 harness: "claude",
                 name: "EXAMPLE_OVERLAY_VAR",
                 value: "example"
               }
             })

    assert host_message =~ "unknown_host rule"
    assert host_message =~ "host missing-host is not configured for claude"

    assert %{code: "unknown_harness", message: harness_message} =
             set.(%{
               origin: "user:carla",
               params: %{
                 host: host,
                 harness: "unknown-harness",
                 name: "EXAMPLE_OVERLAY_VAR",
                 value: "example"
               }
             })

    assert harness_message =~ "unknown_harness rule"
    assert Placement.env_overlays(ctx.db) == []
  end

  test "host env writes and canonical list enforce admin while preserving attributed storage",
       ctx do
    handlers = Gateway.handlers(%{db: ctx.db})
    host = Placement.local_host_name()

    {:pending, _operator_device} =
      Devices.pair(ctx.db, %{
        device_id: "operator-device",
        claimed_name: "Operator",
        platform: nil,
        model: nil
      })

    assert %{is_admin: false} = Devices.user(ctx.db, "operator")

    operator = create_session(ctx.db, "operator-session", "operator")
    Roles.create!(ctx.db, "operator", "operator", operator.session_key)

    assert %{host_environment: %{"valuePresent" => true, "value" => nil}} =
             handlers["host-env-set"].(%{
               origin: "user:carla",
               params: %{
                 host: host,
                 harness: "claude",
                 name: "EXAMPLE_OVERLAY_VAR",
                 value: "example"
               }
             })

    assert %{code: "forbidden", message: "admin required"} =
             handlers["host-env-set"].(%{
               origin: "agent:operator",
               params: %{
                 host: host,
                 harness: "claude",
                 name: "NODE_OPTIONS",
                 value: "--require=example"
               }
             })

    assert %{code: "forbidden", message: "admin required"} =
             handlers["host-env-unset"].(%{
               origin: "agent:operator",
               params: %{host: host, harness: "claude", name: "EXAMPLE_OVERLAY_VAR"}
             })

    assert %{code: "forbidden", message: "admin required"} =
             handlers["host-env-list"].(%{
               origin: "agent:operator",
               params: %{host: host, harness: "claude"}
             })

    assert %{
             overlays: [
               %{"name" => "EXAMPLE_OVERLAY_VAR", "value" => nil, "valuePresent" => true}
             ]
           } =
             handlers["host-env-list"].(%{
               origin: "user:carla",
               params: %{host: host, harness: "claude"}
             })

    assert [%{name: "EXAMPLE_OVERLAY_VAR", value: "example", set_by: "user:carla"}] =
             Placement.env_overlays(ctx.db)
  end

  test "host-toolchain-set replaces one ordered registry row set and previews the PATH switch",
       ctx do
    config =
      ctx.catalog_base
      |> gateway_config(ctx.db, 0)
      |> Map.put(:cli_bin, "/local/bin")

    set = Gateway.handlers(config)["host-toolchain-set"]
    host = Placement.local_host_name()

    assert %{
             host: ^host,
             dirs: ["/tools/one", "/tools/two"],
             set_by: "user:carla",
             set_at: set_at,
             effect:
               "this host's adapter PATH is now fully constructed: /local/bin:/tools/one:/tools/two:/usr/local/bin:/usr/bin:/bin"
           } =
             set.(%{
               origin: "user:carla",
               params: %{host: host, dirs: ["/tools/one", "/tools/two"]}
             })

    assert is_integer(set_at)

    assert {:ok,
            [
              [^host, 0, "/tools/one", "user:carla", ^set_at],
              [^host, 1, "/tools/two", "user:carla", ^set_at]
            ]} =
             DB.query(
               ctx.db,
               "SELECT host, position, dir, setBy, setAt FROM host_toolchain_dirs ORDER BY position"
             )

    assert %{code: "unknown_host", message: message} =
             set.(%{
               origin: "user:carla",
               params: %{host: "missing-host", dirs: ["/tools"]}
             })

    assert message =~ "unknown_host rule"

    assert %{
             host: ^host,
             dirs: [],
             effect: "this host's adapter PATH now keeps the inherited value unchanged"
           } = set.(%{origin: "user:carla", params: %{host: host, dirs: []}})

    assert {:ok, []} = DB.query(ctx.db, "SELECT host FROM host_toolchain_dirs")
  end

  test "host-toolchain-set refuses a resolved non-admin agent", ctx do
    handlers = Gateway.handlers(%{db: ctx.db})
    host = Placement.local_host_name()

    {:pending, _operator_device} =
      Devices.pair(ctx.db, %{
        device_id: "toolchain-operator-device",
        claimed_name: "Toolchain operator",
        platform: nil,
        model: nil
      })

    operator = create_session(ctx.db, "toolchain-operator-session", "operator")
    Roles.create!(ctx.db, "operator", "operator", operator.session_key)

    assert %{code: "forbidden", message: "admin required"} =
             handlers["host-toolchain-set"].(%{
               origin: "agent:operator",
               params: %{host: host, dirs: ["/tools"]}
             })
  end

  test "update-clients refuses non-admin callers and enumerates satellites for admins", ctx do
    register_hosts(ctx.db, %{
      "alpha" => %{
        ssh: "carla@alpha.local",
        base_dir: "/srv/alpha",
        cli_bin: "/srv/alpha/bin"
      },
      "beta" => %{ssh: "beta.local", base_dir: "/srv/beta", cli_bin: nil}
    })

    handler = Gateway.handlers(gateway_config(ctx.catalog_base, ctx.db, 0))["update-clients"]

    # A RESOLVED non-admin, not an unknown caller: an unknown origin is refused
    # by resolution failing, which would keep this green even if every real
    # non-admin were wrongly authorized. Pair a second user (the cold-start rule
    # gives admin only to the first) and refuse THAT principal.
    {:pending, _guest_device} =
      Devices.pair(ctx.db, %{
        device_id: "guest-device",
        claimed_name: "Guest",
        platform: nil,
        model: nil
      })

    refute match?(%{is_admin: true}, Devices.user(ctx.db, "guest"))

    assert %{code: "forbidden", message: "admin required"} =
             handler.(%{
               origin: "user:guest",
               session_key: nil,
               params: %{}
             })

    # Prove the admin BIT is what decided, not a resolution failure that
    # produces the same refusal shape: the same principal, promoted, passes.
    %{is_admin: true} = Devices.set_user_admin(ctx.db, "guest", true)
    assert %{hosts: _} = handler.(%{origin: "user:guest", session_key: nil, params: %{}})
    %{is_admin: false} = Devices.set_user_admin(ctx.db, "guest", false)

    assert %{
             hosts: [
               %{name: "alpha", ssh: "carla@alpha.local", cli_bin: "/srv/alpha/bin"},
               %{name: "beta", ssh: "beta.local", cli_bin: nil}
             ]
           } =
             handler.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{}
             })
  end

  test "add-user lets an admin add admins and non-admins but refuses a non-admin", ctx do
    handler = Gateway.handlers(gateway_config(ctx.catalog_base, ctx.db, 0))["add-user"]

    assert %{user: %{"userId" => "second-admin", "isAdmin" => true}} =
             handler.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{user_id: "second-admin", is_admin: true}
             })

    assert %{user: %{"userId" => "guest", "isAdmin" => false}} =
             handler.(%{
               origin: "user:second-admin",
               session_key: nil,
               params: %{user_id: "guest", is_admin: false}
             })

    assert %{code: "forbidden", message: "admin required"} =
             handler.(%{
               origin: "user:guest",
               session_key: nil,
               params: %{user_id: "blocked", is_admin: false}
             })

    assert Devices.user(ctx.db, "blocked") == nil
  end

  test "duplicate add-user returns a typed conflict", ctx do
    handler = Gateway.handlers(gateway_config(ctx.catalog_base, ctx.db, 0))["add-user"]
    call = %{origin: "user:carla", session_key: nil, params: %{user_id: "guest"}}

    assert %{user: %{"userId" => "guest"}} = handler.(call)
    assert %{code: "user_exists", message: "user already exists: guest"} = handler.(call)
    assert Devices.user(ctx.db, "guest") != nil
  end

  test "a crash-recovered turn warns that side effects are unknown, not undone", ctx do
    # Boot recovery terminalizes an interrupted turn as "outcome unknown". The
    # in-chat marker must tell the agent to VERIFY before repeating anything
    # non-idempotent — re-running `mix test` is fine, re-running a deploy is not.
    {:appended, message} =
      Projection.append(ctx.db, %{
        session_key: "k1",
        role: "user",
        content: "do the thing",
        sender: "user:carla"
      })

    {:ok, seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: message.id,
        origin: "user:carla",
        prompt: "do the thing"
      })

    :ok = DB.execute(ctx.db, "UPDATE turns SET status='running' WHERE seq=#{seq}")
    _ = Ledger.recover_running(ctx.db)

    assert [%{error: reason}] =
             ctx.db |> Ledger.unpublished_terminals() |> Enum.filter(&(&1.seq == seq))

    start_supervised!({Tightbeam.Firehose.Hub, name: Tightbeam.Firehose.Hub})

    :ok =
      Tightbeam.Firehose.Hub.register(Tightbeam.Firehose.Hub, self(), %{
        mode: :subscribed,
        db: ctx.db,
        user_id: "carla",
        is_admin: false
      })

    :ok =
      Tightbeam.Firehose.Hub.subscribe(Tightbeam.Firehose.Hub, self(), "turn-failed-marker", %{
        "classes" => ["message.created"],
        "sessionKey" => "k1"
      })

    publisher = Gateway.terminal_publisher_for_test(ctx.db)
    # The marker is appended before the wire publish; the publish leg needs a
    # live registry that this test does not care about.
    try do
      publisher.(%{session_key: "k1", message_id: nil, status: "failed_unknown", error: reason})
    catch
      :exit, _ -> :ok
    end

    assert_receive {:firehose_notice, %{"class" => "message.created"} = notice}
    assert_message_notice_matches_rest!(ctx.db, notice)
    assert notice["payload"]["messageType"] == "substrate"
    :ok = Tightbeam.Firehose.Hub.delivered(Tightbeam.Firehose.Hub, self())
    :sys.get_state(Tightbeam.Firehose.Hub)
    refute_receive {:firehose_notice, %{"class" => "message.created"}}, 0

    marker =
      ctx.db
      |> Projection.list_after("k1", nil, 100)
      |> Enum.find(&String.starts_with?(&1.content || "", "[turn failed]"))

    assert marker, "crash recovery must append the turn-failed notice"
    assert marker.message_type == "substrate"
    assert marker.marker == nil
    assert marker.content =~ "side effects are UNKNOWN, not undone"
    assert marker.content =~ "non-idempotent"
  end

  test "an ordinary failure with a known reason gets NO unknown-outcome warning", ctx do
    publisher = Gateway.terminal_publisher_for_test(ctx.db)

    try do
      publisher.(%{
        session_key: "k2",
        message_id: nil,
        status: "failed",
        error: "model refused the request"
      })
    catch
      :exit, _ -> :ok
    end

    marker =
      ctx.db
      |> Projection.list_after("k2", nil, 100)
      |> Enum.find(&String.starts_with?(&1.content || "", "[turn failed]"))

    assert marker
    assert marker.content =~ "model refused the request"
    refute marker.content =~ "side effects are UNKNOWN"
  end

  test "register-host with the LOCAL hostname never touches the boot-owned credential server",
       ctx do
    local = Tightbeam.Placement.local_host_name()
    base_dir = move_test_base(ctx.db, "local-host-reregistration", local)
    config = gateway_config(base_dir, ctx.db, 0)
    start_runtime_supervisor()
    handlers = Gateway.handlers(config)

    local_server = GenServer.whereis(Credentials.server(local))

    # An operator assimilating the gateway's own hostname (plausible re-sweep
    # mistake) must be inert for credential supervision: replacing the local
    # server with a foreign base_dir + non-nil ssh wedges every local spawn
    # until restart (fail-closed), and Placement.hosts/1 ignores the registry
    # entry for the local name anyway.
    assert %{host: %{"host" => ^local}} =
             handlers["register-host"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 name: local,
                 ssh: "dev@#{local}",
                 base_dir: "/remote/definitely-elsewhere"
               }
             })

    assert GenServer.whereis(Credentials.server(local)) == local_server,
           "local credential server was replaced by re-registering the local hostname"

    refute Enum.any?(Supervisor.which_children(Tightbeam.RuntimeSupervisor), fn {id, _, _, _} ->
             id == {Credentials, local}
           end),
           "re-registering the local hostname minted a dynamic credential child"
  end

  # A satellite's OPERATOR shell has no session and therefore no endpoint: the
  # gateway injects a per-session token into every agent it launches there, and
  # an operator running `tightbeam onboard` is not one of those. Assimilation
  # left that shell with no url and no token at all, so onboarding — a three-
  # phase conversation with the gateway — died on ENOENT reading gateway.json,
  # and the documented install could not be completed on any assimilated host.
  # Registration is where the gateway learns the host exists, and it is the only
  # party that knows both its advertised url and the org token.
  test "register-host provisions the satellite's operator endpoint file", ctx do
    start_runtime_supervisor()
    machine = "endpoint-worker"
    base_dir = move_test_base(ctx.db, "endpoint-provisioning", machine)

    File.write!(
      Path.join(base_dir, "gateway.json"),
      JSON.encode!(%{port: 11_373, cliToken: "tbc_org_secret"})
    )

    Application.put_env(:tightbeam, :advertised_url, "http://gateway.example:11373")
    on_exit(fn -> Application.delete_env(:tightbeam, :advertised_url) end)
    parent = self()

    sh = fn command ->
      if hd(command) == "rsync" and
           Path.basename(Enum.at(command, -2)) == "gateway.json" do
        stage_file = Enum.at(command, -2)

        send(
          parent,
          {:staged, File.read!(stage_file), Bitwise.band(File.stat!(stage_file).mode, 0o777)}
        )
      end

      send(parent, {:command, command})
      {"", 0}
    end

    handlers = Gateway.handlers(gateway_config(base_dir, ctx.db, 11_373) |> Map.put(:sh, sh))

    assert %{host: %{"host" => ^machine}} =
             handlers["register-host"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{name: machine, ssh: machine, base_dir: "/remote/tb"}
             })

    assert_receive {:staged, content, 0o600}

    assert JSON.decode!(content) == %{
             "url" => "http://gateway.example:11373",
             "cliToken" => "tbc_org_secret",
             "machine" => machine
           }

    assert_receive {:command, ["rsync" | _] = rsync}
    assert List.last(rsync) == "#{machine}:/remote/tb/"

    # Staged and rsynced, never interpolated into a command line: the org token
    # must not appear in the satellite's process table.
    refute Enum.any?(rsync, &String.contains?(&1, "tbc_org_secret"))
    refute File.exists?(Path.join([base_dir, "staging", "gateway-files", machine]))
  end

  test "register-host refuses a satellite when the gateway has no advertised url", ctx do
    start_runtime_supervisor()
    machine = "unreachable-gateway-worker"
    base_dir = move_test_base(ctx.db, "endpoint-no-advertised-url", machine)

    File.write!(
      Path.join(base_dir, "gateway.json"),
      JSON.encode!(%{port: 11_373, cliToken: "tbc_org_secret"})
    )

    Application.delete_env(:tightbeam, :advertised_url)

    handlers =
      Gateway.handlers(
        gateway_config(base_dir, ctx.db, 11_373)
        |> Map.put(:sh, fn command -> flunk("unexpected command: #{inspect(command)}") end)
      )

    # Fail at registration rather than at the operator's first `onboard`: a host
    # with an ssh destination is a satellite, and a satellite whose gateway has no
    # advertised url cannot be reached by its own adapters either.
    assert %{code: "advertised_url_missing", message: message} =
             handlers["register-host"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{name: machine, ssh: machine, base_dir: "/remote/tb"}
             })

    assert message =~ "TIGHTBEAM_ADVERTISED_URL"
    assert Placement.hosts(base_dir, ctx.db)[machine].base_dir == "/remote/tb"
  end

  test "register-host raises a host-named error when credential child startup fails", ctx do
    machine = "credential-worker-start-failure"
    base_dir = move_test_base(ctx.db, "credential-server-start-failure", machine)
    {:ok, rejecting_supervisor} = RejectingCredentialSupervisor.start_link()

    handler =
      Gateway.handlers(
        gateway_config(base_dir, ctx.db, 0)
        |> Map.put(:credential_supervisor, rejecting_supervisor)
      )["register-host"]

    assert_raise RuntimeError,
                 "failed to start credential server for host #{machine}: :deliberate_start_failure",
                 fn ->
                   handler.(%{
                     origin: "user:carla",
                     session_key: nil,
                     params: %{name: machine, ssh: machine, base_dir: "/remote/failed"}
                   })
                 end

    assert Placement.hosts(base_dir, ctx.db)[machine].base_dir == "/remote/failed"
  end

  test "spawn proceeds after a live remote readiness probe", ctx do
    base_dir = move_test_base(ctx.db, "spawn-ready")
    parent = self()

    # The catalog derives per {host, harness}, so the target host must be in the
    # registry the catalog server reads before it can hold a catalog for it.
    register_hosts(ctx.db, %{
      "worker" => %{ssh: "worker", base_dir: "/remote/tb", cli_bin: nil}
    })

    await_host_catalog("worker", "claude")

    sh = fn command ->
      send(parent, {:spinup_command, command})
      successful_readiness_probe(command)
    end

    start_supervised!(%{
      id: :ready_spawn_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0) |> Map.put(:sh, sh))["spawn"]

    assert %{session_key: session_key} =
             spawn.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Remote",
                 host: "worker",
                 idempotency_key: "spawn-remote"
               }
             })

    assert Org.get(ctx.db, session_key).host == "worker"
    assert_receive {:spinup_command, ["ssh" | _]}
  end

  test "explicit spawn and tune do not gate model names on either host catalog", ctx do
    base_dir = move_test_base(ctx.db, "per-host-validate", "worker")
    parent = self()

    sh = fn command ->
      send(parent, {:spinup_command, command})
      successful_readiness_probe(command)
    end

    start_supervised!(%{
      id: :per_host_validate_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    register_hosts(ctx.db, %{
      "worker" => %{ssh: "worker", base_dir: "/remote/tb", cli_bin: nil}
    })

    await_host_catalog("worker", "claude")

    # Two discovery catalogs disagree. Neither is selection authority.
    put_host_catalog("testhost", "claude", ["gateway-only-model"])
    put_host_catalog("worker", "claude", ["worker-only-model"])

    spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0) |> Map.put(:sh, sh))["spawn"]

    place = fn host, model, key ->
      spawn.(%{
        origin: "user:carla",
        session_key: nil,
        params: %{display_name: "S #{key}", host: host, model: model, idempotency_key: key}
      })
    end

    assert %{session_key: on_worker} = place.("worker", "worker-only-model", "k-worker-ok")
    assert Org.get(ctx.db, on_worker).host == "worker"

    assert %{session_key: other_worker} =
             place.("worker", "gateway-only-model", "k-worker-other")

    assert %Model{family: "gateway-only-model"} = Org.get(ctx.db, other_worker).model

    candidate = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})
    tune = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["tune"]
    start_lane!(ctx.db, "k1")

    retune = fn model ->
      tune.(%{
        origin: "user:carla",
        session_key: "k1",
        params: %{setting: "set_model", model: model}
      })
    end

    assert %{ok: true} = retune.("worker-only-model")
    assert %Model{family: "worker-only-model"} = Org.get(ctx.db, "k1").model
  end

  test "an empty catalog does not hide a missing destination credential", ctx do
    base_dir = role_test_base("client-version-empty")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)

    degrade_host_catalog(
      "testhost",
      "codex",
      {:empty_catalog_for_client_version, "0.99.0"}
    )

    assert %{code: "host_unready", message: message} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{
                 setting: "set_harness",
                 harness: "codex",
                 model: "gpt-5.6-sol",
                 effort: "medium"
               }
             })

    assert message =~ "no credential for openai on testhost"
    refute message =~ "client_version"
  end

  # Acceptance 2: the gateway no longer needs a credential for a harness it does
  # not itself run. SATELLITE.md carried the opposite rule until this change.
  test "a harness with no GATEWAY credential still spawns on a satellite that has one", ctx do
    base_dir = move_test_base(ctx.db, "satellite-only-harness", "worker")
    parent = self()

    sh = fn command ->
      send(parent, {:spinup_command, command})
      successful_readiness_probe(command)
    end

    start_supervised!(%{
      id: :satellite_only_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    register_hosts(ctx.db, %{
      "worker" => %{ssh: "worker", base_dir: "/remote/tb", cli_bin: nil}
    })

    await_host_catalog("worker", "claude")

    put_host_catalog("worker", "claude", ["worker-only-model"])
    degrade_host_catalog("testhost", "claude", {:needs_onboarding, :no_credential})

    credential_status = fn :anthropic, host ->
      if host == "worker", do: :onboarded, else: {:needs_onboarding, :missing}
    end

    spawn =
      Gateway.handlers(
        gateway_config(base_dir, ctx.db, 0)
        |> Map.put(:sh, sh)
        |> Map.put(:credential_status, credential_status)
      )["spawn"]

    assert %{session_key: session_key} =
             spawn.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "SatOnly",
                 host: "worker",
                 model: "worker-only-model",
                 idempotency_key: "k-sat-only"
               }
             })

    assert Org.get(ctx.db, session_key).host == "worker"

    # The gateway's own host still refuses, and blames ITSELF rather than
    # demanding a grant for a machine that already has one.
    assert %{message: message} =
             spawn.(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "OnGateway",
                 host: "testhost",
                 model: "worker-only-model",
                 idempotency_key: "k-sat-only-gw"
               }
             })

    assert message =~ "no credential for anthropic on testhost"
    assert message =~ "Run on testhost: tightbeam onboard anthropic"
    refute message =~ "GATEWAY host"
    refute message =~ "onboard anthropic on worker"
  end

  test "kungfu-scaffold is admin-tier and commits a real starter that composes cleanly", ctx do
    base_dir = role_test_base("kungfu-scaffold")
    scaffold = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["kungfu-scaffold"]

    assert %{code: "forbidden", message: "admin required"} =
             scaffold.(%{
               origin: "user:not-admin",
               params: %{name: "demo", purpose: "Help a team do demo work."}
             })

    refute File.exists?(Path.join(base_dir, "identity"))

    expected_relatives = [
      "archetypes/demo-role.toml",
      "guidance/demo-role.md",
      "skills/demo-example/SKILL.md",
      "rails/demo-example.toml",
      "kungfu/demo/capabilities.md",
      "kungfu/demo/preferred-models.md",
      "kungfu/demo/intake.md",
      "kungfu/demo/manifest.toml",
      "kungfu/demo/README.md"
    ]

    assert %{kungfu: "demo", paths: paths} =
             scaffold.(%{
               origin: "user:carla",
               params: %{name: "demo", purpose: "Help a team do demo work."}
             })

    identity_dir = Path.join(base_dir, "identity")

    assert Enum.map(paths, &Path.relative_to(&1, identity_dir)) == expected_relatives

    for relative <- expected_relatives do
      assert File.regular?(Path.join(identity_dir, relative))
    end

    manifest = Toml.decode!(File.read!(Path.join(identity_dir, "archetypes/demo-role.toml")))
    assert manifest["name"] == "demo-role"
    assert manifest["skills"] == []
    refute Map.has_key?(manifest, "where")
    assert manifest["guidance"]["text"] =~ ~s(#include "demo-role.md")

    skill = File.read!(Path.join(identity_dir, "skills/demo-example/SKILL.md"))
    assert skill =~ ~r/\A---\nname: demo-example\ndescription: .+\n---\n\n/s

    capabilities = File.read!(Path.join(identity_dir, "kungfu/demo/capabilities.md"))
    assert capabilities =~ "Root archetype: `demo-role`"
    assert capabilities =~ "| Capability | What adoption provides | Conversation watch-fors |"

    preferred_models = File.read!(Path.join(identity_dir, "kungfu/demo/preferred-models.md"))
    assert preferred_models =~ "| Activity | Wants | Minds, in order (park if none) |"

    intake = File.read!(Path.join(identity_dir, "kungfu/demo/intake.md"))
    assert intake =~ "Destination: `identity/kungfu/demo/capabilities.md`"
    assert intake =~ "Destination: `identity/kungfu/demo/preferred-models.md`"
    assert intake =~ "`tightbeam config set default-archetype demo-role`"

    bundle_manifest =
      Toml.decode!(File.read!(Path.join(identity_dir, "kungfu/demo/manifest.toml")))

    assert bundle_manifest == %{
             "purpose" => "Help a team do demo work.",
             "root_archetype" => "demo-role"
           }

    readme = File.read!(Path.join(identity_dir, "kungfu/demo/README.md"))
    assert readme =~ "tightbeam-kungfu-crafting"
    assert readme =~ "identity/archetypes"

    archetypes = Archetypes.load!(base_dir)
    assert archetypes["demo-role"].skills == []
    assert Archetypes.guidance(archetypes["demo-role"]) =~ "# demo role"

    rail_manifest = Toml.decode!(File.read!(Path.join(identity_dir, "rails/demo-example.toml")))
    assert [starter_statute] = rail_manifest["statute"]
    assert starter_statute["name"] == "demo-example"
    assert starter_statute["archetypes"] == ["demo-role"]

    statutes = Rails.load!(base_dir)
    statute = Enum.find(statutes, &(&1.name == "demo-example"))
    assert statute.pattern == "TIGHTBEAM_KUNGFU_TEMPLATE_PLACEHOLDER_NEVER_MATCHES"

    template_manifest =
      File.read!(Path.expand("../priv/kungfu-template/kungfu/<name>/manifest.toml", __DIR__))

    assert template_manifest =~ ~s(root_archetype = "<name>.<name>-role")

    template_capabilities =
      File.read!(Path.expand("../priv/kungfu-template/kungfu/<name>/capabilities.md", __DIR__))

    assert template_capabilities =~ "Root archetype: `<name>.<name>-role`."

    template_intake =
      File.read!(Path.expand("../priv/kungfu-template/kungfu/<name>/intake.md", __DIR__))

    assert template_intake =~
             "`tightbeam config set default-archetype <name>.<name>-role`."

    template_skill =
      File.read!(Path.expand("../priv/kungfu-template/skills/<name>-example/SKILL.md", __DIR__))

    assert template_skill =~ "`<name>.<name>-role`"

    template_rail =
      File.read!(Path.expand("../priv/kungfu-template/rails/<name>-example.toml", __DIR__))

    assert template_rail =~ ~s(archetypes = ["<name>.<name>-role"])

    assert {"2\n", 0} = System.cmd("git", ["rev-list", "--count", "HEAD"], cd: identity_dir)

    assert {"kungfu-scaffold: demo|user:carla|user-carla@tightbeam.local\n", 0} =
             System.cmd("git", ["log", "-1", "--format=%s|%an|%ae"], cd: identity_dir)

    before = Map.new(expected_relatives, &{&1, File.read!(Path.join(identity_dir, &1))})

    assert_raise ArgumentError,
                 "kungfu scaffold target already exists: identity/archetypes/demo-role.toml",
                 fn ->
                   scaffold.(%{
                     origin: "user:carla",
                     params: %{name: "demo", purpose: "Help a team do demo work."}
                   })
                 end

    assert Map.new(expected_relatives, &{&1, File.read!(Path.join(identity_dir, &1))}) == before
    assert {"2\n", 0} = System.cmd("git", ["rev-list", "--count", "HEAD"], cd: identity_dir)
    assert {"", 0} = System.cmd("git", ["status", "--short"], cd: identity_dir)
  end

  test "invalid spawn overrides fail before spinup or any session side effect", ctx do
    base_dir = role_test_base("invalid-overrides")
    Archetypes.load!(base_dir)
    parent = self()

    sh = fn command ->
      send(parent, {:spinup_command, command})
      {"", 0}
    end

    spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0) |> Map.put(:sh, sh))["spawn"]

    invalid = [
      nil,
      %{"unknown" => true},
      %{"skills_add" => "not-a-list"},
      %{"skills_add" => [1]},
      %{"skills_add" => ["missing"]},
      %{"guidance_extra" => 1},
      %{"guidance_extra" => ~s(#include "missing.md")}
    ]

    {:ok, [[before_count]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM sessions")

    for {overrides, index} <- Enum.with_index(invalid) do
      result =
        spawn.(%{
          origin: "user:carla",
          session_key: nil,
          params: %{
            display_name: "Invalid",
            idempotency_key: "invalid-overrides-#{index}",
            overrides: overrides
          }
        })

      assert result.code == "config_denied"
      assert result.detail.code == "invalid_overrides"
      assert is_binary(result.message)
    end

    assert {:ok, [[^before_count]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM sessions")
    refute_received {:spinup_command, _}
  end

  test "invalid spawn overrides still precede an invalid harness", ctx do
    base_dir = role_test_base("override-before-harness")
    Archetypes.load!(base_dir)

    result =
      Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["spawn"].(%{
        origin: "user:carla",
        session_key: nil,
        params: %{
          display_name: "Invalid both",
          idempotency_key: "override-before-harness",
          harness: "not-a-harness",
          overrides: %{"skills_add" => ["missing-skill"]}
        }
      })

    assert %{code: "config_denied", detail: %{code: "invalid_overrides"}} = result
  end

  test "semantically empty spawn overrides store NULL and the bare identity name", ctx do
    base_dir = role_test_base("empty-overrides")
    Archetypes.load!(base_dir)

    start_supervised!(%{
      id: :empty_override_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["spawn"]

    created =
      spawn.(%{
        origin: "user:carla",
        session_key: nil,
        params: %{
          display_name: "No effective override",
          idempotency_key: "empty-overrides",
          overrides: %{
            "skills_add" => [],
            "guidance_extra" => "   "
          }
        }
      })

    session = Org.get(ctx.db, created.session_key)
    assert session.overrides == nil
    assert session.identity_name == "default"

    assert {:ok, [[nil, "default"]]} =
             DB.query(
               ctx.db,
               "SELECT overrides, identityName FROM sessions WHERE sessionKey = ?1",
               [session.session_key]
             )
  end

  test "set_model moves a resident harness session before recording the selection", ctx do
    base_dir = role_test_base("override-set-model")
    put_skill!(base_dir, "review", "# Review")
    base = Archetypes.load!(base_dir)["default"]

    {:ok, overrides} =
      Archetypes.normalize_overrides(base_dir, base, %{"skills_add" => ["review"]})

    config = gateway_config(base_dir, ctx.db, 0)
    identity_name = Placement.identity_name(config, base, overrides, :claude)
    Org.set_identity(ctx.db, "k1", overrides, identity_name)
    local_host = Placement.local_host_name()
    Org.set_host(ctx.db, "k1", local_host)
    Org.append_pointer(ctx.db, "k1", "existing-session", "created")
    start_lane!(ctx.db, "k1")

    start_supervised!({Tightbeam.Firehose.Hub, name: Tightbeam.Firehose.Hub})

    :ok =
      Tightbeam.Firehose.Hub.register(Tightbeam.Firehose.Hub, self(), %{
        mode: :subscribed,
        db: ctx.db,
        user_id: "carla",
        is_admin: false
      })

    :ok =
      Tightbeam.Firehose.Hub.subscribe(Tightbeam.Firehose.Hub, self(), "model-retune", %{
        "classes" => ["transition.recorded", "message.created"],
        "sessionKey" => "k1"
      })

    adapter = start_supervised!({TuneAdapterStub, {self(), resident: true}})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    put_host_catalog(local_host, "claude", ["claude-sonnet-4-6"])

    assert %{ok: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_model", model: "claude-sonnet-4-6"}
             })

    assert_receive {:adapter_key, {:claude, "shared", ^local_host}}
    assert_receive {:tune_residency_checked, "existing-session"}

    assert_receive {:tune_session_switched, "existing-session",
                    %Model{family: "claude-sonnet-4-6"}, _cwd, _mcp_servers, guidance}

    assert guidance =~ "Tightbeam · default"
    assert_receive {:tune_session_closed, "existing-session"}
    assert Org.get(ctx.db, "k1").model == Model.new("claude-sonnet-4-6")

    assert %{harness_session_id: "switched-session", reason: "loaded"} =
             Org.current_pointer(ctx.db, "k1")

    assert %{message_type: "marker", marker: marker_facts} =
             ctx.db
             |> Projection.list_after("k1", nil, 100)
             |> Enum.find(&(&1.message_type == "marker"))

    assert marker_facts.kind == "model-retune"
    assert marker_facts.from == "fable"
    assert marker_facts.to == "claude-sonnet-4-6"

    assert_receive {:firehose_notice, %{"class" => "transition.recorded"} = message_notice}
    assert_message_notice_matches_rest!(ctx.db, message_notice)
    assert message_notice["payload"]["marker"]["kind"] == "model-retune"
    :ok = Tightbeam.Firehose.Hub.delivered(Tightbeam.Firehose.Hub, self())
    :sys.get_state(Tightbeam.Firehose.Hub)
    refute_receive {:firehose_notice, %{"class" => "transition.recorded"}}, 0
    refute_receive {:firehose_notice, %{"class" => "message.created"}}, 0
  end

  test "set_model keeps a superseded session's failed close beside the committed switch", ctx do
    base_dir = role_test_base("override-set-model-close-failed")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    local_host = Placement.local_host_name()
    Org.set_host(ctx.db, "k1", local_host)
    Org.append_pointer(ctx.db, "k1", "existing-session", "created")
    start_lane!(ctx.db, "k1")

    adapter =
      start_supervised!(
        {TuneAdapterStub, {self(), resident: true, close_result: {:error, :closed}}}
      )

    start_supervised!({CoordinatorStub, {adapter, self()}})
    put_host_catalog(local_host, "claude", ["claude-sonnet-4-6"])

    assert %{ok: true, diagnostic: diagnostic} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_model", model: "claude-sonnet-4-6"}
             })

    assert_receive {:tune_session_closed, "existing-session"}
    assert Org.get(ctx.db, "k1").model == Model.new("claude-sonnet-4-6")

    assert %{
             "kind" => "cleanup",
             "operation" => "session/close",
             "sessionId" => "existing-session",
             "status" => "unverified",
             "cause" => %{"kind" => "closed"}
           } = diagnostic
  end

  test "runtime tune hides unknown, foreign, retired, and process targets behind one refusal",
       ctx do
    retired = create_session(ctx.db, "retired-tune", "carla")
    Org.retire(ctx.db, retired.session_key, "user:carla", 1_000)
    tune = Gateway.handlers(gateway_config(ctx.catalog_base, ctx.db, 0))["tune"]

    calls = [
      %{origin: "user:other-owner", session_key: "missing-tune"},
      %{origin: "user:other-owner", session_key: "k1"},
      %{origin: "user:carla", session_key: retired.session_key},
      %{origin: "process:automation", session_key: "k1"}
    ]

    results =
      Enum.map(calls, fn call ->
        tune.(Map.put(call, :params, %{setting: "set_model", model: "claude-fable-5"}))
      end)

    assert Enum.uniq(results) == [
             %{ok: false, code: "not_found", message: "session not found"}
           ]
  end

  test "an idle lane with durable queued work refuses tune before adapter mutation", ctx do
    base_dir = role_test_base("queued-tune-fence")
    Archetypes.load!(base_dir)

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:on_tune_fence, fn ->
        assert {:ok, _seq} =
                 Ledger.enqueue(ctx.db, %{
                   session_key: "k1",
                   message_id: "queued-before-tune",
                   origin: "user:carla",
                   prompt: "queued"
                 })
      end)

    local_host = Placement.local_host_name()
    Org.set_host(ctx.db, "k1", local_host)
    put_host_catalog(local_host, "claude", ["claude-sonnet-4-6"])
    start_lane!(ctx.db, "k1")

    adapter = start_supervised!({TuneAdapterStub, {self(), resident: true}})
    start_supervised!({CoordinatorStub, {adapter, self()}})

    assert %{ok: false, code: "turn_in_progress"} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_model", model: "claude-sonnet-4-6"}
             })

    refute_received {:tune_residency_checked, _sid}
  end

  test "same-harness names refuse without a pointer, barrier, or tombstone", ctx do
    start_lane!(ctx.db, "k1")
    before = Org.get(ctx.db, "k1")

    {:ok, [[before_messages]]} =
      DB.query(ctx.db, "SELECT count(*) FROM messages WHERE sessionKey = 'k1'")

    assert %{ok: false, code: "same_harness"} =
             Gateway.handlers(gateway_config(ctx.catalog_base, ctx.db, 0))["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_harness", harness: "claude", model: "fable"}
             })

    assert Org.get(ctx.db, "k1") == before
    assert Org.current_pointer(ctx.db, "k1") == nil

    assert {:ok, [[^before_messages]]} =
             DB.query(ctx.db, "SELECT count(*) FROM messages WHERE sessionKey = 'k1'")
  end

  test "Fast changes one live control and never writes stored intent", ctx do
    base_dir = role_test_base("fast-tune")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    local_host = Placement.local_host_name()
    Org.set_host(ctx.db, "k1", local_host)
    Org.append_pointer(ctx.db, "k1", "fast-session", "created")
    start_lane!(ctx.db, "k1")
    before = Org.get(ctx.db, "k1")

    adapter = start_supervised!({FastTuneAdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})

    assert %{
             ok: true,
             fast: "on",
             fast_status: "known",
             fast_persistence: "ephemeral",
             projection_committed: nil,
             engine_context: "preserved"
           } =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_fast_mode", fastMode: "on"}
             })

    assert_receive {:fast_applied, "fast-session", "on"}
    assert Org.get(ctx.db, "k1") == before

    assert %{
             runtimeStatus: "known",
             fastStatus: "known",
             fast: "on",
             fastPersistence: "ephemeral",
             display: %{fastMode: "on"},
             capabilities: %{setFastMode: %{supported: true}}
           } = Gateway.session_status("k1", ctx.db)
  end

  test "set_model reports a resident switch failure and leaves the selected model unchanged",
       ctx do
    base_dir = role_test_base("resident-set-model-failure")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    before = Org.get(ctx.db, "k1").model
    local_host = Placement.local_host_name()
    Org.set_host(ctx.db, "k1", local_host)
    Org.append_pointer(ctx.db, "k1", "resident-session", "created")
    start_lane!(ctx.db, "k1")

    raw = %{
      "code" => -32602,
      "message" => "Invalid value for config option model: claude-sonnet-4-6"
    }

    refusal =
      Tightbeam.ErrorDiagnostic.diagnosed(
        raw,
        Tightbeam.ErrorDiagnostic.from_reason(raw,
          operation: "session/set_config_option",
          phase: "model",
          config_id: "model",
          offered_options: [%{"value" => "opus[1m]", "name" => "Opus 5.5"}]
        )
      )

    adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(), resident: true, switch_result: {:error, {:model_apply_failed, refusal}}}}
      )

    start_supervised!({CoordinatorStub, adapter})
    put_host_catalog(local_host, "claude", ["claude-sonnet-4-6"])

    assert %{ok: false, code: "model_apply_failed", message: message, offeredOptions: options} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_model", model: "claude-sonnet-4-6"}
             })

    assert message == raw["message"]
    assert options == [%{"value" => "opus[1m]", "name" => "Opus 5.5"}]

    assert_receive {:tune_session_switched, "resident-session",
                    %Model{family: "claude-sonnet-4-6"}, _cwd, _mcp_servers, _guidance}

    assert Org.get(ctx.db, "k1").model == before
    assert Org.current_pointer(ctx.db, "k1").harness_session_id == "resident-session"
    refute_receive {:tune_session_closed, "resident-session"}
  end

  test "set_model succeeds without claiming a running model when the harness reports none",
       ctx do
    base_dir = role_test_base("resident-set-model-unconfirmed")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    local_host = Placement.local_host_name()
    Org.set_host(ctx.db, "k1", local_host)
    Org.append_pointer(ctx.db, "k1", "resident-session", "created")
    start_lane!(ctx.db, "k1")

    adapter =
      start_supervised!({TuneAdapterStub, {self(), resident: true, current_model: nil}})

    start_supervised!({CoordinatorStub, adapter})

    assert %{
             ok: true,
             model: nil,
             running_status: "not reported by claude",
             requested: %{model: "claude-sonnet-4-6"}
           } =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_model", model: "claude-sonnet-4-6"}
             })

    assert %Model{family: "claude-sonnet-4-6"} = Org.get(ctx.db, "k1").model
  end

  test "a spawned Claude session can be tuned before its first prompt", ctx do
    opts = [resident: true, switch_result: {:error, :fork_requires_prompted_session}]
    config = claude_tune_fixture(ctx, "spawn-engine", opts)

    assert %{ok: true, requested: %{model: "claude-sonnet-4-6"}, applies: "now"} =
             tune_claude_fixture(config)

    assert_receive {:tune_session_created, %Model{family: "claude-sonnet-4-6"}}
    assert_receive {:tune_session_closed, "spawn-engine"}
    assert Org.current_pointer(ctx.db, "k1").harness_session_id == "replacement-session"
    assert Org.get(ctx.db, "k1").model.family == "claude-sonnet-4-6"
  end

  test "a cold Claude tune after a harness swap saves the selection when the transcript is absent",
       ctx do
    Org.set_harness(ctx.db, "k1", "codex", "openai", Model.new("gpt-5.6-sol"))
    Org.append_pointer(ctx.db, "k1", "other-harness-engine", "created")

    Org.set_harness(
      ctx.db,
      "k1",
      "claude",
      "anthropic",
      Model.new("claude-sonnet-4-6", effort: "high")
    )

    missing = %{"code" => -32002, "message" => "Resource not found"}
    diagnostic = Tightbeam.ErrorDiagnostic.from_reason(missing, operation: "session/load")
    reason = Tightbeam.ErrorDiagnostic.diagnosed(missing, diagnostic)

    config =
      claude_tune_fixture(ctx, "post-swap-engine", resident: false, load_result: {:error, reason})

    before = Org.current_pointer(ctx.db, "k1")

    assert %{ok: true, applies: "next_turn", projection_committed: true} =
             tune_claude_fixture(config, %{setting: "set_reasoning", reasoningLevel: "medium"})

    assert_receive {:tune_session_loaded, "post-swap-engine",
                    %Model{family: "claude-sonnet-4-6", effort: "medium"}, _cwd, _mcp, _guidance}

    assert Org.current_pointer(ctx.db, "k1") == before
    assert Org.get(ctx.db, "k1").model.effort == "medium"
    refute_received {:tune_session_created, _}
    refute_received {:tune_session_closed, _}
  end

  test "a cold Claude tune reloads a persisted conversation with the requested model", ctx do
    config = claude_tune_fixture(ctx, "persisted-engine", resident: false)
    before = Org.current_pointer(ctx.db, "k1")

    assert %{ok: true, applies: "now", engine_context: "preserved"} = tune_claude_fixture(config)

    assert_receive {:tune_session_loaded, "persisted-engine", %Model{family: "claude-sonnet-4-6"},
                    _cwd, _mcp, _guidance}

    assert Org.current_pointer(ctx.db, "k1") == before
    assert Org.get(ctx.db, "k1").model.family == "claude-sonnet-4-6"
    refute_received {:tune_session_created, _}
    refute_received {:tune_session_closed, _}
  end

  for {label, load_error, origin} <- [
        {"timeout", :timeout, "acp_transport"},
        {"transport close", :closed, "acp_transport"},
        {"JSON-RPC error", %{"code" => -32603, "message" => "Internal error"}, "acp_adapter"}
      ] do
    test "a Claude tune load #{label} leaves the conversation and stored selection intact", ctx do
      reason = unquote(Macro.escape(load_error))

      diagnostic =
        Tightbeam.ErrorDiagnostic.from_reason(reason,
          operation: "session/load",
          origin: unquote(origin)
        )

      failure = Tightbeam.ErrorDiagnostic.diagnosed(reason, diagnostic)
      sid = "existing-engine"

      config = claude_tune_fixture(ctx, sid, resident: false, load_result: {:error, failure})
      pointer = Org.current_pointer(ctx.db, "k1")
      model = Org.get(ctx.db, "k1").model

      assert %{
               ok: false,
               code: "model_apply_failed",
               diagnostic: %{"operation" => "session/load"}
             } =
               tune_claude_fixture(config)

      assert_receive {:tune_session_loaded, ^sid, %Model{family: "claude-sonnet-4-6"}, _cwd, _mcp,
                      _guidance}

      assert Org.current_pointer(ctx.db, "k1") == pointer
      assert Org.get(ctx.db, "k1").model == model
      refute_received {:tune_session_created, _}
      refute_received {:tune_session_closed, _}
    end
  end

  defp claude_tune_fixture(ctx, sid, opts) do
    base_dir = role_test_base(sid)
    Archetypes.load!(base_dir)
    host = Placement.local_host_name()
    Org.set_host(ctx.db, "k1", host)
    Org.append_pointer(ctx.db, "k1", sid, "created")
    start_lane!(ctx.db, "k1")
    adapter = start_supervised!({TuneAdapterStub, {self(), opts}})
    start_supervised!({CoordinatorStub, adapter})
    put_host_catalog(host, "claude", ["claude-sonnet-4-6"])
    gateway_config(base_dir, ctx.db, 0)
  end

  defp tune_claude_fixture(config, params \\ %{setting: "set_model", model: "claude-sonnet-4-6"}) do
    Gateway.handlers(config)["tune"].(%{
      origin: "user:carla",
      session_key: "k1",
      params: params
    })
  end

  test "initial set_model reports the harness selection when it differs from the request", ctx do
    base_dir = role_test_base("initial-set-model-mismatch")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    candidate = start_supervised!({ReportedCandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})
    start_lane!(ctx.db, "k1")

    assert %{
             ok: true,
             model: "claude-sonnet-4-6",
             running_label: "Sonnet 4.6",
             requested: %{model: "claude-opus-5-5"},
             projection_committed: true
           } =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_model", model: "claude-opus-5-5"}
             })

    assert_receive {:candidate_selected, %Model{family: "claude-opus-5-5"},
                    %Model{family: "claude-sonnet-4-6"}}

    assert %Model{family: "claude-opus-5-5"} = Org.get(ctx.db, "k1").model
    assert Org.current_pointer(ctx.db, "k1").harness_session_id == "candidate-reported"
  end

  for {harness, provider, family} <- [
        {"claude", "anthropic", "claude-sonnet-4-6"},
        {"codex", "openai", "gpt-5.6-sol"}
      ] do
    test "#{harness} model and effort requests apply in place during a running turn", ctx do
      harness = unquote(harness)
      provider = unquote(provider)
      family = unquote(family)
      base_dir = role_test_base("resident-set-model-running-" <> harness)
      Archetypes.load!(base_dir)
      config = gateway_config(base_dir, ctx.db, 0)
      local_host = Placement.local_host_name()
      origin = "user:" <> Org.get(ctx.db, "k1").owner_user_id
      Org.set_host(ctx.db, "k1", local_host)

      Org.set_harness(
        ctx.db,
        "k1",
        harness,
        provider,
        Model.new("source-model", effort: "medium")
      )

      Org.append_pointer(ctx.db, "k1", "running-session", "created")
      put_host_catalog(local_host, harness, [family])
      adapter = start_supervised!({TuneAdapterStub, {self(), resident: true}})
      start_supervised!({CoordinatorStub, {adapter, self()}})
      {seq, _message} = enqueue_gateway_prompt!(ctx.db, "k1", origin, "finish once")
      parent = self()

      start_lane!(ctx.db, "k1", fn _turn ->
        send(parent, {:set_model_turn_started, self()})

        receive do
          :finish_set_model_turn -> {:ok, %{}}
        end
      end)

      assert_receive {:set_model_turn_started, runner}

      for params <- [
            %{setting: "set_model", model: family, effort: "high"},
            %{setting: "set_reasoning", reasoningLevel: "low"}
          ] do
        assert %{
                 ok: true,
                 accepted: true,
                 applies: "after_turn",
                 projection_committed: true,
                 running_model: nil,
                 running_status: "current inference not observed"
               } =
                 Gateway.handlers(config)["tune"].(%{
                   origin: origin,
                   session_key: "k1",
                   params: params
                 })

        assert_receive {:tune_config_applied, "running-session", %Model{family: ^family}}
        assert Org.current_pointer(ctx.db, "k1").harness_session_id == "running-session"
        assert Ledger.running?(ctx.db, "k1")
        refute_received {:tune_session_switched, _, _, _, _, _}
        refute_received {:tune_session_closed, _}
      end

      assert Org.get(ctx.db, "k1").model == Model.new(family, effort: "low")
      send(runner, :finish_set_model_turn)

      assert eventually(fn ->
               DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq]) ==
                 {:ok, [["delivered"]]}
             end)

      assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT count(*) FROM turns WHERE sessionKey='k1'")
    end
  end

  test "running configuration records the provider alias without replacing the session",
       ctx do
    base_dir = role_test_base("running-config-alias")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    host = Placement.local_host_name()
    origin = "user:" <> Org.get(ctx.db, "k1").owner_user_id
    Org.set_host(ctx.db, "k1", host)
    Org.append_pointer(ctx.db, "k1", "running-session", "created")
    put_host_catalog(host, "claude", ["claude-sonnet-4-6"])
    actual = Model.new("sonnet", effort: "high")

    adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(), resident: true, apply_result: {:ok, actual}, current_model: actual}}
      )

    start_supervised!({CoordinatorStub, {adapter, self()}})
    {_seq, _message} = enqueue_gateway_prompt!(ctx.db, "k1", origin, "keep running")
    parent = self()

    start_lane!(ctx.db, "k1", fn _ ->
      send(parent, {:alias_runner, self()})

      receive do
        :finish -> {:ok, %{}}
      end
    end)

    assert_receive {:alias_runner, worker}

    assert %{
             ok: true,
             applies: "after_turn",
             model: "sonnet",
             effort: "high",
             projection_committed: true
           } =
             Gateway.handlers(config)["tune"].(%{
               origin: origin,
               session_key: "k1",
               params: %{setting: "set_model", model: "claude-sonnet-4-6", effort: "high"}
             })

    assert Org.get(ctx.db, "k1").model == actual
    assert Org.current_pointer(ctx.db, "k1").harness_session_id == "running-session"
    assert Ledger.running?(ctx.db, "k1")
    refute_received {:tune_session_closed, _}
    send(worker, :finish)
  end

  test "running configuration reports an adapter exit as an unknown runtime outcome", ctx do
    base_dir = role_test_base("running-config-adapter-exit")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    host = Placement.local_host_name()
    origin = "user:" <> Org.get(ctx.db, "k1").owner_user_id
    Org.set_host(ctx.db, "k1", host)
    Org.append_pointer(ctx.db, "k1", "running-session", "created")
    put_host_catalog(host, "claude", ["claude-sonnet-4-6"])
    before = Org.get(ctx.db, "k1").model

    adapter = start_supervised!({TuneAdapterStub, {self(), resident: true, apply_result: :exit}})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    {seq, _message} = enqueue_gateway_prompt!(ctx.db, "k1", origin, "keep running")
    parent = self()

    start_lane!(ctx.db, "k1", fn _ ->
      send(parent, {:exit_runner, self()})

      receive do
        :finish -> {:ok, %{}}
      end
    end)

    assert_receive {:exit_runner, worker}

    assert %{ok: false, code: "runtime_config_unknown", diagnostic: %{}} =
             Gateway.handlers(config)["tune"].(%{
               origin: origin,
               session_key: "k1",
               params: %{setting: "set_model", model: "claude-sonnet-4-6", effort: "high"}
             })

    assert_received {:tune_config_applied, "running-session", _model}
    assert Org.get(ctx.db, "k1").model == before
    assert Org.current_pointer(ctx.db, "k1").harness_session_id == "running-session"
    assert Ledger.running?(ctx.db, "k1")
    send(worker, :finish)

    # The refusal must not take the session lane down with it: the running
    # turn still reaches its own terminal result.
    assert eventually(fn ->
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq]) ==
               {:ok, [["delivered"]]}
           end)
  end

  test "running configuration reports an adapter checkout exit without stopping the lane", ctx do
    base_dir = role_test_base("running-config-checkout-exit")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    host = Placement.local_host_name()
    origin = "user:" <> Org.get(ctx.db, "k1").owner_user_id
    Org.set_host(ctx.db, "k1", host)
    Org.append_pointer(ctx.db, "k1", "running-session", "created")
    put_host_catalog(host, "claude", ["claude-sonnet-4-6"])
    before = Org.get(ctx.db, "k1").model

    # The adapter checkout runs inside the lane ahead of any adapter call; an
    # exit there (a coordinator that is busy past its checkout timeout, or
    # gone) must reach the caller as a decodable refusal too.
    start_supervised!({CoordinatorStub, {fn _key -> exit(:deliberate_checkout_exit) end, self()}})
    {seq, _message} = enqueue_gateway_prompt!(ctx.db, "k1", origin, "keep running")
    parent = self()

    lane =
      start_lane!(ctx.db, "k1", fn _ ->
        send(parent, {:residency_exit_runner, self()})

        receive do
          :finish -> {:ok, %{}}
        end
      end)

    assert_receive {:residency_exit_runner, worker}

    assert %{ok: false, code: "runtime_config_unknown", diagnostic: %{}} =
             Gateway.handlers(config)["tune"].(%{
               origin: origin,
               session_key: "k1",
               params: %{setting: "set_model", model: "claude-sonnet-4-6", effort: "high"}
             })

    assert_received {:adapter_key, _key}
    refute_received {:tune_config_applied, _, _}
    assert Org.get(ctx.db, "k1").model == before
    assert Process.alive?(lane)
    assert Ledger.running?(ctx.db, "k1")
    send(worker, :finish)

    assert eventually(fn ->
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq]) ==
               {:ok, [["delivered"]]}
           end)
  end

  test "a running turn can request its own model change and receive a decoded refusal", ctx do
    base_dir = role_test_base("self-issued-running-config")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    host = Placement.local_host_name()
    origin = "user:" <> Org.get(ctx.db, "k1").owner_user_id
    Org.set_host(ctx.db, "k1", host)
    Org.append_pointer(ctx.db, "k1", "running-session", "created")
    put_host_catalog(host, "claude", ["claude-sonnet-4-6"])
    before = Org.get(ctx.db, "k1").model
    adapter = start_supervised!({TuneAdapterStub, {self(), resident: true, apply_result: :exit}})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    {seq, _} = enqueue_gateway_prompt!(ctx.db, "k1", origin, "change my own model")
    parent = self()

    lane =
      start_lane!(ctx.db, "k1", fn _ ->
        result =
          Gateway.handlers(config)["tune"].(%{
            origin: "session:k1",
            principal: {:session, "k1"},
            session_key: "k1",
            params: %{setting: "set_model", model: "claude-sonnet-4-6", effort: "high"}
          })

        send(parent, {:self_tune_result, self(), JSON.decode!(JSON.encode!(result))})

        receive do
          :finish -> {:ok, %{}}
        end
      end)

    assert_receive {:self_tune_result, worker,
                    %{"ok" => false, "code" => "runtime_config_unknown", "diagnostic" => %{}}},
                   5_000

    assert Process.alive?(lane)
    assert Process.alive?(worker)
    assert Ledger.running?(ctx.db, "k1")
    assert Org.get(ctx.db, "k1").model == before
    send(worker, :finish)

    assert eventually(fn ->
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq]) ==
               {:ok, [["delivered"]]}
           end)
  end

  test "a lane admission exit refuses an unsent model change while the turn survives", ctx do
    base_dir = role_test_base("running-config-boundary-exit")
    Archetypes.load!(base_dir)
    host = Placement.local_host_name()
    origin = "user:" <> Org.get(ctx.db, "k1").owner_user_id
    Org.set_host(ctx.db, "k1", host)
    put_host_catalog(host, "claude", ["claude-sonnet-4-6"])
    before = Org.get(ctx.db, "k1").model
    {seq, _} = enqueue_gateway_prompt!(ctx.db, "k1", origin, "keep running")
    parent = self()

    lane =
      start_lane!(ctx.db, "k1", fn _ ->
        send(parent, {:boundary_runner, self()})

        receive do
          :finish -> {:ok, %{}}
        end
      end)

    assert_receive {:boundary_runner, worker}
    {gone, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^gone, :normal}
    config = Map.put(gateway_config(base_dir, ctx.db, 0), :lane_manager, gone)

    result =
      Gateway.handlers(config)["tune"].(%{
        origin: origin,
        session_key: "k1",
        params: %{setting: "set_model", model: "claude-sonnet-4-6"}
      })

    assert %{
             "ok" => false,
             "code" => "runtime_config_not_sent",
             "diagnostic" => %{"kind" => "exit", "sent" => false, "stacktrace" => [_ | _]}
           } = JSON.decode!(JSON.encode!(result))

    assert Process.alive?(lane)
    assert Ledger.running?(ctx.db, "k1")
    assert Org.get(ctx.db, "k1").model == before
    refute_received {:tune_config_applied, _, _}
    send(worker, :finish)

    assert eventually(fn ->
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq]) ==
               {:ok, [["delivered"]]}
           end)
  end

  for failure <- [:overload, :timeout, :exception] do
    @model_read_failure failure
    test "running model change preserves #{@model_read_failure} evidence through dispatch", ctx do
      failure = @model_read_failure
      base_dir = role_test_base("running-model-read-#{failure}")
      Archetypes.load!(base_dir)
      host = Placement.local_host_name()
      origin = "user:" <> Org.get(ctx.db, "k1").owner_user_id
      Org.set_host(ctx.db, "k1", host)
      put_host_catalog(host, "claude", ["claude-sonnet-4-6"])
      {seq, _} = enqueue_gateway_prompt!(ctx.db, "k1", origin, "keep running")
      parent = self()

      lane =
        start_lane!(ctx.db, "k1", fn _ ->
          send(parent, {:model_read_runner, self()})

          receive do
            :finish -> {:ok, %{}}
          end
        end)

      assert_receive {:model_read_runner, worker}
      proxy = start_supervised!({ModelReadFailureDB, {ctx.db, self(), failure}})
      config = gateway_config(base_dir, proxy, 0)
      handlers = Gateway.handlers(config)
      Rules.load!(base_dir, Map.keys(handlers))

      call = %{
        verb: "tune",
        origin: origin,
        session_key: "k1",
        params: %{setting: "set_model", model: "claude-sonnet-4-6"}
      }

      previous_timeout = Application.get_env(:tightbeam, :db_call_timeout_ms)
      Application.put_env(:tightbeam, :db_call_timeout_ms, 1_000)

      try do
        case failure do
          :overload ->
            assert {:error, %{code: "db_overloaded"}} = Dispatch.dispatch(ctx.db, handlers, call)

          :timeout ->
            error = assert_raise DB.Timeout, fn -> Dispatch.dispatch(ctx.db, handlers, call) end
            assert error.operation == "db.query"
            assert error.effect_state == "unknown"
            assert is_binary(error.db_call_id)

          :exception ->
            assert {:error,
                    %{
                      code: "server_error",
                      diagnostic: %{
                        "exception" => %{"type" => "FunctionClauseError", "stacktrace" => stack}
                      }
                    }} = Dispatch.dispatch(ctx.db, handlers, call)

            assert Enum.any?(stack, &String.contains?(&1, "Tightbeam.Org.to_session"))
        end
      after
        if previous_timeout,
          do: Application.put_env(:tightbeam, :db_call_timeout_ms, previous_timeout),
          else: Application.delete_env(:tightbeam, :db_call_timeout_ms)
      end

      assert_received {:model_read_failed, ^failure}
      assert Process.alive?(lane)
      assert Ledger.running?(ctx.db, "k1")
      send(worker, :finish)

      assert eventually(fn ->
               DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq]) ==
                 {:ok, [["delivered"]]}
             end)
    end
  end

  describe "session status reports its host's credential kind" do
    setup ctx do
      base =
        Path.join(
          System.tmp_dir!(),
          "gateway-credential-kind-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(base)
      on_exit(fn -> File.rm_rf!(base) end)
      Archetypes.load!(role_test_base("session-status-credential-kind"))

      # `Credentials.server/1` resolves to the local name, so the session's host
      # must BE this machine for the status read to reach the owner started here.
      Application.put_env(:tightbeam, :local_host_name, "kindhost")

      Org.create(ctx.db, %{
        session_key: "k-kind",
        display_name: "Kind",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "kindhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("claude-sonnet-5", effort: "medium")
      })

      %{cred_base: base}
    end

    # start_supervised! rather than start_link: this server registers under the
    # module name that `Credentials.server/1` resolves to for the local host, so
    # a leaked one would answer for every later test in the run. ExUnit owning
    # its lifecycle is what keeps that from happening.
    defp owner!(base) do
      home = Tightbeam.Homes.home_path(base, "kindhost", :claude)
      warm = ["env", "CLAUDE_CONFIG_DIR=#{home}", "claude", "-p", "ok", "--model", "sonnet"]

      runner = fn argv ->
        assert argv == warm, "unexpected credential fixture command: #{inspect(argv)}"
        {"", 0}
      end

      start_supervised!(
        {Credentials, name: Credentials, base_dir: base, machine: "kindhost", sh: runner}
      )

      Credentials
    end

    defp bank!(base, kind) do
      server = owner!(base)
      bank_into!(server, kind)
      server
    end

    defp bank_into!(server, kind) do
      {:ok, staging, lease_id} = Credentials.begin_onboard(:anthropic, server)
      File.write!(Path.join(staging, ".credentials.json"), "credential-bytes")
      :ok = Credentials.finish_onboard(:anthropic, kind, lease_id, server)
    end

    test "an API-key host reports apiKey", ctx do
      bank!(ctx.cred_base, :api_key)

      assert Gateway.session_status("k-kind", ctx.db).display.credentialKind == "apiKey"
    end

    test "a subscription host reports subscription", ctx do
      bank!(ctx.cred_base, :subscription)

      assert Gateway.session_status("k-kind", ctx.db).display.credentialKind == "subscription"
    end

    test "a host with no credential reports its own state, not a missing field", ctx do
      owner!(ctx.cred_base)

      display = Gateway.session_status("k-kind", ctx.db).display

      # Absence is a VALUE. A client that saw the field vanish could not tell
      # "no credential here" from a decoder change.
      assert Map.has_key?(display, :credentialKind)
      assert display.credentialKind == "none"
    end

    test "an unreadable credential store refuses status instead of reporting none", ctx do
      store = Tightbeam.Homes.home_path(ctx.cred_base, "kindhost", :claude)
      target = Path.join(ctx.cred_base, "credential-target")
      File.mkdir_p!(target)
      File.mkdir_p!(Path.dirname(store))
      File.ln_s!(target, store)
      owner!(ctx.cred_base)

      assert {:error, 503, "credential_store_unreadable", message} =
               Gateway.session_status("k-kind", ctx.db)

      assert message =~ store
      refute message =~ ~s(credentialKind: "none")
    end

    # The test that distinguishes "resolved at read time" from "stamped on the
    # row" — a row-stamped implementation passes all three above and fails this.
    test "the reported kind flips when the host is re-onboarded on the other kind", ctx do
      server = bank!(ctx.cred_base, :subscription)
      assert Gateway.session_status("k-kind", ctx.db).display.credentialKind == "subscription"

      bank_into!(server, :api_key)

      # The session row was never touched between the two reads.
      assert Gateway.session_status("k-kind", ctx.db).display.credentialKind == "apiKey"
    end

    test "a Pi session reports the persisted local provider's credential kind", ctx do
      store = Providers.provider_path(ctx.cred_base, "spark")
      File.mkdir_p!(Path.dirname(store))

      File.write!(
        store,
        JSON.encode!(%{
          "name" => "spark",
          "type" => "local-openai",
          "endpoint" => "https://spark.example/v1"
        })
      )

      metadata =
        Path.join([
          ctx.cred_base,
          "homes",
          "kindhost",
          "pi",
          ".tightbeam",
          "local-openai-credential.json"
        ])

      File.mkdir_p!(Path.dirname(metadata))
      File.write!(metadata, JSON.encode!(%{"provider" => "local_openai", "kind" => "api_key"}))

      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE sessions SET harness = 'pi', provider = 'local_openai' WHERE sessionKey = 'k-kind'"
        )

      owner!(ctx.cred_base)

      assert Gateway.session_status("k-kind", ctx.db).display.credentialKind == "apiKey"
    end

    test "Antigravity reports native account kind without consulting the credential owner", ctx do
      settings = [:antigravity_interactive, :antigravity_cli, :antigravity_native_home]
      prior = Map.new(settings, &{&1, Application.fetch_env(:tightbeam, &1)})

      on_exit(fn ->
        Enum.each(prior, fn
          {name, {:ok, value}} -> Application.put_env(:tightbeam, name, value)
          {name, :error} -> Application.delete_env(:tightbeam, name)
        end)
      end)

      Application.put_env(
        :tightbeam,
        :antigravity_cli,
        Path.join(ctx.cred_base, "unavailable-agy")
      )

      Application.put_env(
        :tightbeam,
        :antigravity_native_home,
        Path.join(ctx.cred_base, "unavailable-native-home")
      )

      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 "UPDATE sessions SET harness='antigravity', provider='antigravity' WHERE sessionKey='k-kind'"
               )

      server = owner!(ctx.cred_base)
      owner = Process.whereis(server)
      assert is_pid(owner)

      for enabled? <- [false, true] do
        Application.put_env(:tightbeam, :antigravity_interactive, enabled?)
        status = Gateway.session_status("k-kind", ctx.db)

        assert %{
                 harness: "antigravity",
                 provider: "antigravity",
                 credentialKind: "subscription",
                 authMode: nil
               } = status.display

        assert status.runtimeStatus == "unknown"
        assert Process.whereis(server) == owner
        assert Process.alive?(owner)
      end
    end

    test "dormant Cursor reports its banked credential without offering live choices", ctx do
      refute Tightbeam.Harness.enabled_module("cursor")

      assert {:ok, _} =
               DB.query(
                 ctx.db,
                 "UPDATE sessions SET harness = 'cursor', provider = 'cursor' WHERE sessionKey = 'k-kind'"
               )

      server = owner!(ctx.cred_base)
      assert Gateway.session_status("k-kind", ctx.db).display.credentialKind == "none"

      {:ok, staging, lease_id} = Credentials.begin_onboard(:cursor, server)
      File.write!(Path.join(staging, "api-key"), "fixture-cursor-key\n")
      assert :ok = Credentials.finish_onboard(:cursor, :api_key, lease_id, server)
      assert :api_key = Credentials.kind(:cursor, server)

      status = Gateway.session_status("k-kind", ctx.db)
      assert %{harness: "cursor", provider: "cursor", credentialKind: "apiKey"} = status.display
      assert status.runtimeStatus == "unknown"
      assert status.modelCatalog == %{available: false, models: []}
      assert %{"supported" => false} = status.capabilities.setHarness
    end

    test "an unknown persisted Pi provider fails closed instead of selecting OpenCode", ctx do
      :ok = DB.execute(ctx.db, "PRAGMA ignore_check_constraints = ON")

      try do
        {:ok, _} =
          DB.query(
            ctx.db,
            "UPDATE sessions SET harness = 'pi', provider = 'provider-from-nowhere' WHERE sessionKey = 'k-kind'"
          )

        assert_raise ArgumentError, ~r/unsupported persisted Pi credential provider/, fn ->
          Gateway.session_status("k-kind", ctx.db)
        end
      after
        :ok = DB.execute(ctx.db, "PRAGMA ignore_check_constraints = OFF")
      end
    end
  end

  test "session status preserves each provider in a mixed Pi catalog", ctx do
    Archetypes.load!(role_test_base("session-status-mixed-pi"))

    Org.create(ctx.db, %{
      session_key: "k-mixed-pi",
      display_name: "Mixed Pi catalog",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "pi",
      provider: "opencode_go",
      model: Model.new("opencode-go/gpt-fixture")
    })

    put_host_catalog("testhost", "pi", [
      {"opencode-go/gpt-fixture", [], :opencode_go},
      {"spark/model", [], :local_openai}
    ])

    status = Gateway.session_status("k-mixed-pi", ctx.db)
    assert status.display.provider == "opencode_go"

    assert Map.new(status.modelCatalog.models, &{&1.ref, &1.provider}) == %{
             "opencode-go/gpt-fixture" => "opencode_go",
             "spark/model" => "local_openai"
           }
  end

  # A named field that is accepted and then dropped is the silent-no-op class
  # this codebase keeps producing. `--effort high` with no `--model` says
  # something real; it must reach the spawn, not vanish because the identity
  # could not be built without a family.
  test "a partial selection completes against the default instead of being dropped", ctx do
    base_dir = role_test_base("partial-selection")
    Archetypes.load!(base_dir)

    start_supervised!(%{
      id: :partial_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    put_host_catalog("testhost", "claude", [
      {"claude-fable-5", ["low", "high"]},
      {"claude-sonnet-4-6", ["low", "high"]}
    ])

    config =
      base_dir
      |> gateway_config(ctx.db, 0)
      |> Map.put(:default_model, Model.new("claude-fable-5", effort: "low"))

    spawn_with = fn params, key ->
      Gateway.handlers(config)["spawn"].(%{
        origin: "user:carla",
        session_key: nil,
        params: Map.merge(%{display_name: "Partial #{key}", idempotency_key: key}, params)
      })
    end

    # Effort alone: the DEFAULT model, at the effort named.
    assert %{session_key: only_effort} = spawn_with.(%{effort: "high"}, "k-effort")
    assert Org.get(ctx.db, only_effort).model == Model.new("claude-fable-5", effort: "high")

    # Nothing named: the default, untouched.
    assert %{session_key: neither} = spawn_with.(%{}, "k-neither")
    assert Org.get(ctx.db, neither).model == Model.new("claude-fable-5", effort: "low")

    # Naming only a model leaves effort absent for the harness to choose.
    assert %{session_key: only_model} = spawn_with.(%{model: "claude-sonnet-4-6"}, "k-model")
    assert Org.get(ctx.db, only_model).model == Model.new("claude-sonnet-4-6")
  end

  # The OTHER half of the omitted-versus-explicit distinction, and it only
  # means anything as a pair: an omitted context INHERITS, where an explicit
  # default-window selection does not (see the wire round-trip tests). Collapse
  # the two representations into one nil and exactly one of these two breaks,
  # whichever way the collapse falls.
  test "an omitted context inherits from the default, unlike an explicit one", ctx do
    base_dir = role_test_base("omitted-context-inherits")
    Archetypes.load!(base_dir)

    start_supervised!(%{
      id: :omitted_context_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    put_host_catalog("testhost", "claude", [{"claude-fable-5", ["low", "high"]}])

    put_host_catalog_entry("testhost", "claude", %{
      family: "claude-fable-5",
      context: "1m",
      efforts: ["low", "high"]
    })

    config =
      base_dir
      |> gateway_config(ctx.db, 0)
      |> Map.put(:default_model, Model.new("claude-fable-5", context: "1m", effort: "low"))

    assert %{session_key: key} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Omitted",
                 idempotency_key: "k-omitted-context",
                 effort: "high"
               }
             })

    assert Org.get(ctx.db, key).model ==
             Model.new("claude-fable-5", context: "1m", effort: "high"),
           "naming only an effort must keep the default's context"

    # …and the same request with the context NAMED as nil selects the default
    # window instead. Identical params but for one key's presence, opposite
    # outcomes — which is the whole point of carrying presence, and what a
    # nil-dropping `put_named/3` silently made impossible.
    assert %{session_key: explicit} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{
                 display_name: "Explicit",
                 idempotency_key: "k-explicit-context",
                 effort: "high",
                 context: nil
               }
             })

    assert Org.get(ctx.db, explicit).model == Model.new("claude-fable-5", effort: "high"),
           "naming the context as nil must select the default window, not inherit 1m"
  end

  # THE FAMILY EXCEPTION, THROUGH THE SEAM. A unit test on `named_fields/1`
  # proves the field map; it does not prove what `complete/2` builds from it.
  # An explicitly nil family must behave like an absent one — inherit — and
  # never construct a `%Model{family: nil}` that is routed as though nil were
  # a model and refused downstream for the wrong reason.
  test "an explicitly nil family inherits the default rather than becoming a nil model", ctx do
    base_dir = role_test_base("nil-family")
    Archetypes.load!(base_dir)

    start_supervised!(%{
      id: :nil_family_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    put_host_catalog("testhost", "claude", [{"claude-fable-5", ["low", "high"]}])

    config =
      base_dir
      |> gateway_config(ctx.db, 0)
      |> Map.put(:default_model, Model.new("claude-fable-5", effort: "low"))

    # `model: nil` is what the wire delivers for `{"model": null}` now that the
    # router carries an explicit null instead of dropping it.
    for empty <- [nil, ""] do
      key = "k-nil-family-#{inspect(empty)}"

      assert %{session_key: spawned} =
               Gateway.handlers(config)["spawn"].(%{
                 origin: "user:carla",
                 session_key: nil,
                 params: %{
                   display_name: "Nil Family #{inspect(empty)}",
                   idempotency_key: key,
                   model: empty,
                   effort: "high"
                 }
               }),
             "an empty family must not refuse — it is a partial selection"

      assert Org.get(ctx.db, spawned).model ==
               Model.new("claude-fable-5", effort: "high"),
             "the family inherits from the default; the named effort is honoured"
    end
  end

  test "a named effort and an unlisted default are recorded without a catalog gate", ctx do
    base_dir = role_test_base("effort-not-default")
    Archetypes.load!(base_dir)

    start_supervised!(%{
      id: :effort_blame_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    put_host_catalog("testhost", "claude", [{"claude-fable-5", ["low", "high"]}])

    config =
      base_dir
      |> gateway_config(ctx.db, 0)
      |> Map.put(:default_model, Model.new("claude-fable-5", effort: "low"))

    assert %{session_key: named} =
             Gateway.handlers(config)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{display_name: "Named", idempotency_key: "k-blame", effort: "bogus"}
             })

    assert Org.get(ctx.db, named).model == Model.new("claude-fable-5", effort: "bogus")

    dead = Map.put(config, :default_model, Model.new("not-in-catalog", effort: "low"))

    assert %{session_key: unlisted} =
             Gateway.handlers(dead)["spawn"].(%{
               origin: "user:carla",
               session_key: nil,
               params: %{display_name: "Unlisted", idempotency_key: "k-blame-2"}
             })

    assert Org.get(ctx.db, unlisted).model == Model.new("not-in-catalog", effort: "low")
  end

  # An archetype default is a `%Model{}` internally. Publishing it raw put
  # `__struct__`/`family` — an INTERNAL shape — into a client payload, and JSON
  # encoding refused it outright, so every org-options read broke the moment an
  # archetype declared a default model.
  test "archetype defaults and preferences cross org_options as named fields", ctx do
    base_dir = role_test_base("org-options-defaults")
    manifests = Path.join([base_dir, "identity", "archetypes"])
    File.mkdir_p!(manifests)

    File.write!(Path.join(manifests, "defaulted.toml"), """
    name = "defaulted"

    [defaults]
    model = "claude-fable-5"
    effort = "high"
    context = "1m"

    [[model_preferences]]
    model = "gpt-5.6-sol"
    effort = "medium"
    """)

    Archetypes.load!(base_dir)

    inspected =
      Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["inspect"].(%{
        origin: "user:carla",
        session_key: nil,
        params: %{}
      })

    defaulted = Enum.find(inspected.archetypes, &(&1.name == "defaulted"))

    assert defaulted.defaults[:model] == "claude-fable-5"
    assert defaulted.defaults[:effort] == "high"
    assert defaulted.defaults[:context] == "1m"

    assert defaulted.modelPreferences ==
             [%{model: "gpt-5.6-sol", effort: "medium", context: nil}]

    # It must actually SERIALIZE — a `%Model{}` here raised on encode, so the
    # whole payload failed the moment an archetype declared a default model.
    encoded = JSON.encode!(inspected)
    refute encoded =~ "__struct__"
    refute encoded =~ "family"
  end

  test "both model pickers expose a partial catalog without changing its rows", ctx do
    start_supervised!({DB, path: ":memory:", name: DB}, id: :org_picker_db)
    :ok = Placement.ensure_schema(DB)
    Archetypes.load!(role_test_base("picker-completeness"))
    host = Placement.local_host_name()
    Org.set_host(ctx.db, "k1", host)
    put_host_catalog(host, "claude", ["first-model", "second-model"])

    opts =
      Tightbeam.Wire.Router.init(
        db: ctx.db,
        session_status: fn key -> Gateway.session_status(key, ctx.db) end
      )

    get = fn path ->
      conn =
        Plug.Test.conn(:get, path)
        |> Plug.Conn.put_req_header("authorization", "Bearer #{ctx.device.token}")
        |> Tightbeam.Wire.Router.call(opts)

      assert conn.status == 200
      JSON.decode!(conn.resp_body)
    end

    complete_org = get.("/api/org-options")
    complete_session = get.("/api/session-status?sessionKey=k1")["modelCatalog"]
    refute Map.has_key?(complete_org, "modelCatalogPartial")
    refute Map.has_key?(complete_session, "partial")
    assert complete_session["available"] == true

    assert Enum.map(complete_org["models"][host]["claude"], & &1["model"]) ==
             ["first-model", "second-model"]

    assert Enum.map(complete_session["models"], & &1["model"]) ==
             ["first-model", "second-model"]

    replace_catalog_state(fn state ->
      put_in(state.entries[{host, "claude"}][:omitted], 2)
    end)

    catalog_pid = Process.whereis(ModelCatalog)
    :erlang.trace(catalog_pid, true, [:receive])

    partial_org =
      try do
        get.("/api/org-options")
      after
        :erlang.trace(catalog_pid, false, [:receive])
      end

    assert_receive {:trace, ^catalog_pid, :receive, {:"$gen_call", _, :snapshot}}
    refute_received {:trace, ^catalog_pid, :receive, {:"$gen_call", _, _}}

    assert partial_org ==
             Map.put(complete_org, "modelCatalogPartial", %{host => %{"claude" => true}})

    assert get.("/api/session-status?sessionKey=k1")["modelCatalog"] ==
             Map.put(complete_session, "partial", true)

    stale_host_catalog(host, "claude")
    assert get.("/api/org-options") == partial_org

    assert get.("/api/session-status?sessionKey=k1")["modelCatalog"] ==
             Map.put(complete_session, "partial", true)
  end

  # THE WIRE SEAM, both directions. The ruling names the wire as a seam that
  # carries NAMED FIELDS: a 1M selection that crossed as the bare string
  # `claude-fable-5[1m]`, with nothing saying which part was the context, left
  # the client no way to read it and left this side re-parsing on the way back.
  test "the wire publishes a model identity as named fields and resolves it back", ctx do
    Archetypes.load!(role_test_base("wire-named-fields"))
    put_host_catalog("testhost", "claude", [{"claude-fable-5", ["low", "high"]}])

    put_host_catalog_entry("testhost", "claude", %{
      family: "claude-fable-5",
      context: "1m",
      efforts: ["low", "high"]
    })

    Org.create(ctx.db, %{
      session_key: "k-wire",
      display_name: "Wire",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("claude-fable-5", effort: "low")
    })

    Org.append_pointer(ctx.db, "k-wire", "status-wire", "created")

    adapter =
      start_supervised!(
        {TuneAdapterStub, {self(), current_model: Model.new("claude-fable-5", effort: "low")}}
      )

    start_supervised!({CoordinatorStub, {adapter, self()}})

    status = Gateway.session_status("k-wire", ctx.db)

    wide = Enum.find(status.modelCatalog.models, &(&1.context == "1m"))

    # OUTBOUND: the fields are named. `context` is a field a client can read,
    # not a bracket it would have to split off a string itself.
    assert wide.model == "claude-fable-5"
    assert wide.context == "1m"
    assert wide.efforts == ["low", "high"]

    assert Enum.any?(
             status.modelCatalog.models,
             &(&1.model == "claude-fable-5" and is_nil(&1.context))
           )

    # The current selection, likewise.
    assert status.display.modelFamily == "claude-fable-5"
    assert status.display.modelContext == nil
    assert status.display.reasoningLevel == "low"

    # INBOUND: named fields select the 1M variant, without anything parsing a
    # bracket to find it.
    config = gateway_config(role_test_base("wire-named-fields-in"), ctx.db, 0)
    start_lane!(ctx.db, "k-wire")

    assert %{ok: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k-wire",
               params: %{setting: "set_model", model: "claude-fable-5", context: "1m"}
             })

    assert Org.get(ctx.db, "k-wire").model == Model.new("claude-fable-5", context: "1m")
  end

  # A bare model choice leaves both context and effort unspecified.
  test "selecting the default-context row leaves the 1M variant, not inherits it", ctx do
    Archetypes.load!(role_test_base("wire-default-context"))
    put_host_catalog("testhost", "claude", [{"claude-fable-5", ["low"]}])

    put_host_catalog_entry("testhost", "claude", %{
      family: "claude-fable-5",
      context: "1m",
      efforts: ["low"]
    })

    Org.create(ctx.db, %{
      session_key: "k-wide",
      display_name: "Wide",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("claude-fable-5", context: "1m", effort: "low")
    })

    default_row =
      Gateway.session_status("k-wide", ctx.db).modelCatalog.models
      |> Enum.find(&is_nil(&1.context))

    config = gateway_config(role_test_base("wire-default-context-in"), ctx.db, 0)
    adapter = start_supervised!({AdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    start_lane!(ctx.db, "k-wide")

    assert %{ok: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k-wide",
               params: %{setting: "set_model", model: default_row.ref}
             })

    assert Org.get(ctx.db, "k-wide").model == Model.new("claude-fable-5")
  end

  # The picker emits a wire ref, which the gateway sends unchanged. The
  # harness interprets the bracketed context when it applies the selection.
  test "an issued row identity echoed back is passed through as named", ctx do
    Archetypes.load!(role_test_base("wire-echo"))
    put_host_catalog("testhost", "claude", [{"claude-fable-5", ["low"]}])

    put_host_catalog_entry("testhost", "claude", %{
      family: "claude-fable-5",
      context: "1m",
      efforts: ["low"]
    })

    Org.create(ctx.db, %{
      session_key: "k-echo",
      display_name: "Echo",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("claude-fable-5", effort: "low")
    })

    issued =
      Gateway.session_status("k-echo", ctx.db).modelCatalog.models
      |> Enum.find(&(&1.context == "1m"))
      |> Map.fetch!(:ref)

    config = gateway_config(role_test_base("wire-echo-in"), ctx.db, 0)
    adapter = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    start_lane!(ctx.db, "k-echo")

    assert %{ok: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k-echo",
               params: %{setting: "set_model", model: issued}
             })

    stored = Org.get(ctx.db, "k-echo").model
    assert stored.family == issued
    assert stored.context == nil
    assert stored.effort == nil

    # And the identity it publishes for that row is the one it was handed.
    assert Gateway.session_status("k-echo", ctx.db).display.model == issued
  end

  test "session_status splits setModel (one row per model) from setReasoning (current model's tiers)",
       ctx do
    Archetypes.load!(role_test_base("session-status-reasoning"))

    Org.create(ctx.db, %{
      session_key: "k-reasoning",
      display_name: "Reasoning",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "codex",
      provider: "openai",
      model: Model.new("gpt-5.6-sol", effort: "medium")
    })

    Org.append_pointer(ctx.db, "k-reasoning", "status-reasoning", "created")

    adapter =
      start_supervised!(
        {TuneAdapterStub, {self(), current_model: Model.new("gpt-5.6-sol", effort: "medium")}}
      )

    start_supervised!({CoordinatorStub, {adapter, self()}})

    status = Gateway.session_status("k-reasoning", ctx.db)

    assert %{supported: true, options: options} = status.capabilities.setReasoning

    assert Enum.map(options, & &1.value) |> Enum.sort() ==
             Enum.sort(~w(low medium high xhigh max ultra))

    assert Enum.all?(options, &(&1.title == &1.value))
    assert status.capabilities.canChangeReasoning == true

    assert %{supported: true, options: model_options} = status.capabilities.setModel
    refute Enum.any?(model_options, fn o -> String.contains?(o.value, "[") end)
    sol = Enum.find(model_options, &(&1.value == "gpt-5.6-sol"))
    assert sol.title == "GPT-5.6 Sol"
    assert length(Enum.filter(model_options, &(&1.value == "gpt-5.6-sol"))) == 1

    # modelCatalog.models is the client picker's PRIMARY data source
    # (SessionStatusFooter falls back to setModel.options only when the
    # catalog is unavailable) — same one-row-per-model collapse, base refs.
    catalog_models = status.modelCatalog.models
    refute Enum.any?(catalog_models, &String.contains?(&1.ref, "["))
    refute Enum.any?(catalog_models, &String.contains?(&1.id, "["))
    assert Enum.map(catalog_models, & &1.ref) == Enum.uniq(Enum.map(catalog_models, & &1.ref))
    assert Enum.map(catalog_models, & &1.name) == Enum.uniq(Enum.map(catalog_models, & &1.name))
    assert %{name: "GPT-5.6 Sol"} = Enum.find(catalog_models, &(&1.ref == "gpt-5.6-sol"))

    # display.model must match a catalog row (the footer shows it verbatim
    # otherwise, leaking the machine ref) and reasoningLevel carries the tier.
    assert status.display.model == "gpt-5.6-sol"
    assert status.display.reasoningLevel == "medium"
  end

  test "session_status publishes the live harness switch capability", ctx do
    Archetypes.load!(role_test_base("session-status-harness-switch"))
    status = Gateway.session_status("k1", ctx.db)
    session = Org.get(ctx.db, "k1")

    canonical =
      ctx.db
      |> Tightbeam.StateResources.query_session("k1")
      |> Tightbeam.StateResources.session()

    capability = canonical["capabilities"]["setHarness"]

    assert status.capabilities.setHarness == capability
    assert %{"supported" => true, "options" => harness_options} = capability
    assert Map.keys(capability) |> Enum.sort() == ~w(options supported)

    assert Enum.map(harness_options, & &1["value"]) ==
             Enum.map(Tightbeam.Harness.all(), & &1.wire_name())

    assert Enum.all?(harness_options, fn option ->
             Map.keys(option) |> Enum.sort() == ~w(enabled title value) and
               option["title"] == option["value"] and
               option["enabled"] == (option["value"] != session.harness)
           end)

    refute Map.has_key?(capability, "provider")
    refute Map.has_key?(capability, "model")
    refute Map.has_key?(capability, "credential")
  end

  test "session_status separates unknown live runtime from configured intent", ctx do
    Archetypes.load!(role_test_base("session-status-runtime-truth"))
    configured = Org.get(ctx.db, "k1").model

    status = Gateway.session_status("k1", ctx.db)

    assert status.runtimeStatus == "unknown"
    assert status.display.model == "unknown"
    assert status.display.modelFamily == nil
    assert status.display.modelContext == nil
    assert status.display.reasoningLevel == nil
    assert status.switchableModels == %{status: "not_initialized", ids: []}

    assert status.configuredProjection == %{
             model: configured.family,
             context: configured.context,
             effort: configured.effort
           }
  end

  test "discovery reads exact IDs through one already-ready adapter", ctx do
    Archetypes.load!(role_test_base("session-status-switchable-models"))
    Org.append_pointer(ctx.db, "k1", "switchable-session", "created")

    adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(),
          resident: true, advertised_model_ids: {:ok, ["claude-opus-5-5", "claude-opus-5-5[1m]"]}}}
      )

    start_supervised!({CoordinatorStub, {adapter, self()}})

    status = Gateway.switchable_model_status("k1", ctx.db, %{})

    assert status == %{
             status: "available",
             ids: ["claude-opus-5-5", "claude-opus-5-5[1m]"]
           }

    assert_receive {:ready_adapter_key, {:claude, "shared", "testhost"}}
    assert_receive {:advertised_model_ids_read, "switchable-session"}
    refute_receive {:adapter_key, _key}

    :sys.replace_state(adapter, fn {parent, opts} ->
      {parent, Keyword.put(opts, :advertised_model_ids, {:ok, []})}
    end)

    assert Gateway.switchable_model_status("k1", ctx.db, %{}) == %{
             status: "empty",
             ids: []
           }

    :sys.replace_state(adapter, fn {parent, opts} ->
      {parent, Keyword.put(opts, :advertised_model_ids, {:error, :model_capability_unavailable})}
    end)

    assert Gateway.switchable_model_status("k1", ctx.db, %{}) == %{
             status: "unsupported",
             ids: []
           }

    :sys.replace_state(adapter, fn {parent, opts} ->
      {parent, Keyword.put(opts, :advertised_model_ids, {:error, :session_not_initialized})}
    end)

    assert Gateway.switchable_model_status("k1", ctx.db, %{}) == %{
             status: "not_initialized",
             ids: []
           }
  end

  test "legacy session status keeps canonical switchable model refs", ctx do
    Archetypes.load!(role_test_base("session-status-canonical-switchable-models"))
    Org.append_pointer(ctx.db, "k1", "switchable-session", "created")

    adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(),
          resident: true,
          switchable_models:
            {:ok,
             [
               Model.new("claude-opus-5-5"),
               Model.new("claude-opus-5-5", context: "1m")
             ]}}}
      )

    start_supervised!({CoordinatorStub, {adapter, self()}})

    status = Gateway.session_status("k1", ctx.db)

    assert status.switchableModels == %{
             status: "available",
             ids: ["claude-opus-5-5", "claude-opus-5-5[1m]"]
           }

    assert_receive {:switchable_models_read, "switchable-session"}
  end

  test "flag-off canonical status preserves a nonresident session as not initialized", ctx do
    Archetypes.load!(role_test_base("session-status-nonresident-switchable-models"))
    Org.append_pointer(ctx.db, "k1", "not-resident-switchable-session", "created")

    adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(), resident: false, switchable_models: {:error, :session_not_initialized}}}
      )

    start_supervised!({CoordinatorStub, {adapter, self()}})

    assert Gateway.switchable_model_status("k1", ctx.db, %{}) == %{
             status: "not_initialized",
             ids: []
           }

    status = Gateway.session_status("k1", ctx.db)

    assert status.switchableModels == %{status: "not_initialized", ids: []}
    assert_receive {:ready_adapter_key, {:claude, "shared", "testhost"}}
    assert_receive {:tune_residency_checked, "not-resident-switchable-session"}
    refute_receive {:switchable_models_read, "not-resident-switchable-session"}
  end

  test "flag-off switchable model readers preserve adapter residency errors", ctx do
    Archetypes.load!(role_test_base("session-status-switchable-residency-error"))
    Org.append_pointer(ctx.db, "k1", "residency-error-switchable-session", "created")

    adapter_error = {:error, {:adapter_unavailable, :deliberate}}

    adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(), resident: adapter_error, switchable_models: {:ok, [Model.new("hidden")]}}}
      )

    start_supervised!({CoordinatorStub, {adapter, self()}})

    assert Gateway.switchable_model_status("k1", ctx.db, %{}) == %{
             status: "unavailable",
             ids: []
           }

    status = Gateway.session_status("k1", ctx.db)
    assert status.switchableModels == %{status: "unavailable", ids: []}
    refute_receive {:switchable_models_read, "residency-error-switchable-session"}
    refute_receive {:advertised_model_ids_read, "residency-error-switchable-session"}
  end

  test "named account discovery uses its ready adapter for both switchable model projections",
       ctx do
    host = Placement.local_host_name()
    base = role_test_base("discovery-named-account-ready")
    learn_engineering_identity!(base)
    ensure_provider_account_schema!(ctx.db)

    session =
      Org.create(ctx.db, %{
        session_key: "named-account-discovery",
        owner_user_id: "discovery-test-user",
        display_name: "named-account-discovery",
        origin: "user:discovery-test-user",
        archetype: "agentic-engineering.coder",
        host: host,
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    start_lane!(ctx.db, session.session_key)

    account_id =
      select_named_provider_account!(
        ctx.db,
        host,
        "claude",
        "anthropic",
        "Named discovery",
        0
      )

    adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(),
          resident: true,
          advertised_model_ids: {:ok, ["claude-opus-5-5", "claude-opus-5-5[1m]"]},
          switchable_models:
            {:ok,
             [
               Model.new("claude-opus-5-5"),
               Model.new("claude-opus-5-5", context: "1m")
             ]}}}
      )

    start_supervised!(
      {CoordinatorStub,
       {fn
          {:claude, ^account_id, ^host} -> {:ok, adapter, 1}
          _other -> {:error, :adapter_not_ready}
        end, self()}}
    )

    config = account_discovery_config(base, ctx.db)

    assert Gateway.switchable_model_status(session.session_key, ctx.db, config) == %{
             status: "available",
             ids: ["claude-opus-5-5", "claude-opus-5-5[1m]"]
           }

    assert_receive {:ready_adapter_key, {:claude, ^account_id, ^host}}
    assert_receive :discovery_session_new
    assert_receive {:advertised_model_ids_read, "review-created"}
    assert Tightbeam.ProviderAccounts.pointer_account(ctx.db, session.session_key) == account_id
    refute_receive :discovery_prompt

    status =
      Gateway.session_status_readers(ctx.db, config).session_status.(session.session_key)

    assert status.switchableModels == %{
             status: "available",
             ids: ["claude-opus-5-5", "claude-opus-5-5[1m]"]
           }

    assert_receive {:ready_adapter_key, {:claude, ^account_id, ^host}}
    assert_receive {:switchable_models_read, "review-created"}
    refute_receive {:adapter_key, {:claude, ^account_id, ^host}}
    refute_receive :discovery_prompt
  end

  test "ordinary status does not initialize a shared pointer for selected named account", ctx do
    host = Placement.local_host_name()
    base = role_test_base("ordinary-status-named-account")
    learn_engineering_identity!(base)
    ensure_provider_account_schema!(ctx.db)

    session =
      Org.create(ctx.db, %{
        session_key: "ordinary-status-named-account",
        owner_user_id: "discovery-test-user",
        display_name: "ordinary-status-named-account",
        origin: "user:discovery-test-user",
        archetype: "agentic-engineering.coder",
        host: host,
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    start_lane!(ctx.db, session.session_key)

    assert {:ok, :ok} =
             Tightbeam.ProviderAccounts.record_existing_shared(
               ctx.db,
               host,
               "anthropic",
               "claude",
               "subscription",
               "signed_in",
               "ok",
               System.system_time(:millisecond)
             )

    shared_account_id = Tightbeam.ProviderAccounts.shared_id(ctx.db, "claude", host)

    named_account_id =
      select_named_provider_account!(
        ctx.db,
        host,
        "claude",
        "anthropic",
        "Named status account",
        1
      )

    assert shared_account_id != named_account_id

    assert %{"accountId" => ^named_account_id} =
             Tightbeam.ProviderAccounts.serving(ctx.db, "claude", host)

    shared_adapter =
      start_supervised!(
        {TuneAdapterStub, {self(), resident: true}},
        id: :ordinary_status_shared_adapter
      )

    named_adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(),
          resident: true,
          advertised_model_ids: {:ok, ["named-b-only"]},
          switchable_models: {:ok, [Model.new("named-b-only")]}}},
        id: :ordinary_status_named_adapter
      )

    start_supervised!(
      {CoordinatorStub,
       {fn
          {:claude, "shared", ^host} -> {:ok, shared_adapter, 1}
          {:claude, ^named_account_id, ^host} -> {:ok, named_adapter, 2}
          _other -> {:error, :adapter_not_ready}
        end, self()}}
    )

    config = account_discovery_config(base, ctx.db)

    status =
      Gateway.session_status_readers(ctx.db, config).session_status.(session.session_key)

    assert status.switchableModels == %{status: "not_initialized", ids: []}
    assert is_nil(Org.current_pointer(ctx.db, session.session_key))
    assert is_nil(Tightbeam.ProviderAccounts.pointer_account(ctx.db, session.session_key))
    refute_receive :discovery_session_new
    refute_receive :discovery_prompt
    refute_receive {:adapter_key, {:claude, "shared", ^host}}
    refute_receive {:ready_adapter_key, {:claude, "shared", ^host}}
  end

  test "ordinary status binds a selected shared account before either model-list reader", ctx do
    host = Placement.local_host_name()
    base = role_test_base("ordinary-status-selected-shared-account")
    learn_engineering_identity!(base)
    ensure_provider_account_schema!(ctx.db)

    session =
      Org.create(ctx.db, %{
        session_key: "ordinary-status-selected-shared-account",
        owner_user_id: "discovery-test-user",
        display_name: "ordinary-status-selected-shared-account",
        origin: "user:discovery-test-user",
        archetype: "agentic-engineering.coder",
        host: host,
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    start_lane!(ctx.db, session.session_key)

    assert {:ok, :ok} =
             Tightbeam.ProviderAccounts.record_existing_shared(
               ctx.db,
               host,
               "anthropic",
               "claude",
               "subscription",
               "signed_in",
               "ok",
               System.system_time(:millisecond)
             )

    shared_account_id = Tightbeam.ProviderAccounts.shared_id(ctx.db, "claude", host)

    assert %{"accountId" => ^shared_account_id, "revision" => 1} =
             Tightbeam.ProviderAccounts.serving(ctx.db, "claude", host)

    adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(),
          resident: true,
          advertised_model_ids: {:ok, ["shared-account-model"]},
          switchable_models: {:ok, [Model.new("shared-account-model")]}}}
      )

    start_supervised!(
      {CoordinatorStub,
       {fn
          {:claude, "shared", ^host} -> {:ok, adapter, 1}
          _other -> {:error, :adapter_not_ready}
        end, self()}}
    )

    config = account_discovery_config(base, ctx.db)
    assert is_nil(Org.current_pointer(ctx.db, session.session_key))

    status = Gateway.session_status_readers(ctx.db, config).session_status.(session.session_key)

    assert status.switchableModels == %{status: "available", ids: ["shared-account-model"]}

    assert %{harness_session_id: "review-created"} =
             Org.current_pointer(ctx.db, session.session_key)

    assert Tightbeam.ProviderAccounts.pointer_account(ctx.db, session.session_key) ==
             shared_account_id

    assert Gateway.switchable_model_status(session.session_key, ctx.db, config) == %{
             status: "available",
             ids: ["shared-account-model"]
           }

    assert_receive :discovery_session_new
    assert_receive {:switchable_models_read, "review-created"}
    assert_receive {:advertised_model_ids_read, "review-created"}
    refute_receive :discovery_prompt
    refute_receive {:adapter_key, {:claude, ^shared_account_id, ^host}}
  end

  test "discovery closes a new ACP session if serving account changes before pointer append",
       ctx do
    host = Placement.local_host_name()
    base = role_test_base("discovery-account-change-during-new")
    learn_engineering_identity!(base)
    ensure_provider_account_schema!(ctx.db)

    session =
      Org.create(ctx.db, %{
        session_key: "discovery-account-change-during-new",
        owner_user_id: "discovery-test-user",
        display_name: "discovery-account-change-during-new",
        origin: "user:discovery-test-user",
        archetype: "agentic-engineering.coder",
        host: host,
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    start_lane!(ctx.db, session.session_key)

    account_a =
      select_named_provider_account!(
        ctx.db,
        host,
        "claude",
        "anthropic",
        "Named A",
        0
      )

    account_b =
      select_named_provider_account!(
        ctx.db,
        host,
        "claude",
        "anthropic",
        "Named B",
        1
      )

    assert %{"revision" => selected_b_revision, "accountId" => ^account_b} =
             Tightbeam.ProviderAccounts.serving(ctx.db, "claude", host)

    assert {:ok, {:ok, selected_a_revision}} =
             Tightbeam.ProviderAccounts.use_account(ctx.db, account_a, selected_b_revision)

    adapter_a =
      start_supervised!(
        {TuneAdapterStub,
         {self(),
          resident: true,
          advertised_model_ids: {:ok, ["named-a-only"]},
          on_new_session: fn ->
            {:ok, {:ok, _next_revision}} =
              Tightbeam.ProviderAccounts.use_account(ctx.db, account_b, selected_a_revision)

            :ok
          end}},
        id: :discovery_account_change_a_adapter
      )

    adapter_b =
      start_supervised!(
        {TuneAdapterStub,
         {self(), resident: true, advertised_model_ids: {:ok, ["named-b-only"]}}},
        id: :discovery_account_change_b_adapter
      )

    start_supervised!(
      {CoordinatorStub,
       {fn
          {:claude, ^account_a, ^host} -> {:ok, adapter_a, 1}
          {:claude, ^account_b, ^host} -> {:ok, adapter_b, 2}
          _other -> {:error, :adapter_not_ready}
        end, self()}}
    )

    config = account_discovery_config(base, ctx.db)

    assert Gateway.switchable_model_status(session.session_key, ctx.db, config) == %{
             status: "unavailable",
             ids: []
           }

    assert_receive :discovery_session_new
    assert_receive {:tune_session_closed, "review-created"}
    refute_receive {:advertised_model_ids_read, "review-created"}
    refute_receive :discovery_prompt
    assert is_nil(Org.current_pointer(ctx.db, session.session_key))
    assert is_nil(Tightbeam.ProviderAccounts.pointer_account(ctx.db, session.session_key))

    assert Gateway.switchable_model_status(session.session_key, ctx.db, config) == %{
             status: "available",
             ids: ["named-b-only"]
           }

    assert_receive :discovery_session_new
    assert_receive {:advertised_model_ids_read, "review-created"}

    assert %{harness_session_id: "review-created"} =
             Org.current_pointer(ctx.db, session.session_key)

    assert Tightbeam.ProviderAccounts.pointer_account(ctx.db, session.session_key) == account_b
    refute_receive :discovery_prompt
  end

  test "a stale shared account pointer cannot supply named account switchable models", ctx do
    Archetypes.load!(role_test_base("stale-account-discovery"))
    ensure_provider_account_schema!(ctx.db)
    session = Org.get(ctx.db, "k1")
    host = session.host

    assert {:ok, :ok} =
             Tightbeam.ProviderAccounts.record_existing_shared(
               ctx.db,
               host,
               "anthropic",
               "claude",
               "subscription",
               "signed_in",
               "ok",
               System.system_time(:millisecond)
             )

    shared_account_id = Tightbeam.ProviderAccounts.shared_id(ctx.db, "claude", host)

    named_account_id =
      select_named_provider_account!(
        ctx.db,
        host,
        "claude",
        "anthropic",
        "Named after shared",
        1
      )

    Org.append_pointer(ctx.db, session.session_key, "shared-a-session", "created")

    assert :ok =
             Tightbeam.ProviderAccounts.record_pointer_account(
               ctx.db,
               session.session_key,
               "shared-a-session",
               shared_account_id
             )

    shared_adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(),
          resident: true,
          advertised_model_ids: {:ok, ["shared-a-only"]},
          switchable_models: {:ok, [Model.new("shared-a-only")]}}},
        id: :shared_account_discovery_adapter
      )

    named_adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(),
          resident: true,
          advertised_model_ids: {:ok, ["named-b-only"]},
          switchable_models: {:ok, [Model.new("named-b-only")]}}},
        id: :named_account_discovery_adapter
      )

    start_supervised!(
      {CoordinatorStub,
       {fn
          {:claude, "shared", ^host} -> {:ok, shared_adapter, 1}
          {:claude, ^named_account_id, ^host} -> {:ok, named_adapter, 2}
          _other -> {:error, :adapter_not_ready}
        end, self()}}
    )

    config = account_discovery_config(ctx.catalog_base, ctx.db)

    assert Gateway.switchable_model_status(session.session_key, ctx.db, config) == %{
             status: "unavailable",
             ids: []
           }

    assert_receive {:ready_adapter_key, {:claude, ^named_account_id, ^host}}

    status = Gateway.session_status_readers(ctx.db, config).session_status.(session.session_key)

    assert status.switchableModels == %{status: "unavailable", ids: []}
    assert_receive {:ready_adapter_key, {:claude, ^named_account_id, ^host}}
    refute_receive {:advertised_model_ids_read, _sid}
    refute_receive {:switchable_models_read, _sid}
    refute_receive :discovery_session_new
    refute_receive :discovery_prompt

    assert Org.current_pointer(ctx.db, session.session_key).harness_session_id ==
             "shared-a-session"

    assert Tightbeam.ProviderAccounts.pointer_account(ctx.db, session.session_key) ==
             shared_account_id
  end

  test "named account discovery skips a cold adapter without launch or prompt", ctx do
    host = Placement.local_host_name()
    base = role_test_base("discovery-named-account-cold")
    learn_engineering_identity!(base)
    ensure_provider_account_schema!(ctx.db)

    session =
      Org.create(ctx.db, %{
        session_key: "named-account-cold-discovery",
        owner_user_id: "discovery-test-user",
        display_name: "named-account-cold-discovery",
        origin: "user:discovery-test-user",
        archetype: "agentic-engineering.coder",
        host: host,
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    start_lane!(ctx.db, session.session_key)

    account_id =
      select_named_provider_account!(
        ctx.db,
        host,
        "claude",
        "anthropic",
        "Named cold",
        0
      )

    start_supervised!({CoordinatorStub, {fn _key -> {:error, :adapter_not_ready} end, self()}})
    config = account_discovery_config(base, ctx.db)

    assert Gateway.switchable_model_status(session.session_key, ctx.db, config) == %{
             status: "unavailable",
             ids: []
           }

    assert_receive {:ready_adapter_key, {:claude, ^account_id, ^host}}
    refute_receive {:adapter_key, _key}
    refute_receive :discovery_session_new
    refute_receive :discovery_prompt
    assert is_nil(Org.current_pointer(ctx.db, session.session_key))
  end

  test "retained disabled and opaque harness sessions skip switchable model adapter reads", ctx do
    Archetypes.load!(role_test_base("retained-dormant-status"))

    previous = Application.get_env(:tightbeam, :enabled_dormant_harnesses)
    Application.put_env(:tightbeam, :enabled_dormant_harnesses, [])

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:tightbeam, :enabled_dormant_harnesses)
      else
        Application.put_env(:tightbeam, :enabled_dormant_harnesses, previous)
      end
    end)

    start_supervised!(
      {CoordinatorStub, {fn _key -> {:error, :unexpected_adapter_lookup} end, self()}}
    )

    for {harness, index} <- Enum.with_index(["cursor", "opaque-retained-harness"]) do
      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 "UPDATE sessions SET harness = ?1, provider = ?2 WHERE sessionKey = 'k1'",
                 [harness, harness]
               )

      Org.append_pointer(ctx.db, "k1", "retained-#{index}", "created")

      assert Gateway.switchable_model_status("k1", ctx.db, %{}) == %{
               status: "unavailable",
               ids: []
             }

      assert %{switchableModels: %{status: "unavailable", ids: []}, modelCatalog: catalog} =
               Gateway.session_status("k1", ctx.db)

      refute catalog.available
      refute_receive {:ready_adapter_key, _key}
      refute_receive {:adapter_key, _key}
    end
  end

  test "discovery skips a cold Codex adapter without entering its startup gate", ctx do
    Org.set_harness(ctx.db, "k1", "codex", "openai", Model.new("gpt-5.6-sol"))

    start_supervised!({CoordinatorStub, {fn _key -> {:error, :adapter_not_ready} end, self()}})

    assert Gateway.switchable_model_status("k1", ctx.db, %{}) == %{
             status: "unavailable",
             ids: []
           }

    assert_receive {:ready_adapter_key, {:codex, "shared", "testhost"}}
    refute_receive {:adapter_key, _key}
  end

  test "ready adapter initializes a pointerless ordinary session once for discovery", ctx do
    base = role_test_base("discovery-ready-new")
    learn_engineering_identity!(base)
    local = Placement.local_host_name()

    ordinary =
      Org.create(ctx.db, %{
        session_key: "ready-discovery",
        owner_user_id: "discovery-test-user",
        display_name: "ready-discovery",
        origin: "user:discovery-test-user",
        archetype: "agentic-engineering.coder",
        host: local,
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    start_lane!(ctx.db, ordinary.session_key)

    adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(), resident: true, advertised_model_ids: {:ok, ["from-ready-pid"]}}}
      )

    start_supervised!({CoordinatorStub, {adapter, self()}})
    config = gateway_config(base, ctx.db, 0)

    assert is_nil(Org.current_pointer(ctx.db, ordinary.session_key))

    assert Gateway.switchable_model_status(ordinary.session_key, ctx.db, config) == %{
             status: "available",
             ids: ["from-ready-pid"]
           }

    assert_receive :discovery_session_new

    assert %{harness_session_id: "review-created"} =
             Org.current_pointer(ctx.db, ordinary.session_key)

    assert_receive {:advertised_model_ids_read, "review-created"}
    assert_receive {:ready_adapter_key, {:claude, "shared", ^local}}
    refute_receive {:adapter_key, _key}
  end

  test "discovery does not create a pointer for a retired session", ctx do
    local = Placement.local_host_name()

    retired =
      Org.create(ctx.db, %{
        session_key: "retired-discovery",
        owner_user_id: "discovery-test-user",
        display_name: "retired-discovery",
        origin: "user:discovery-test-user",
        archetype: "agentic-engineering.coder",
        host: local,
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    assert %{state: "retired"} =
             Org.retire(ctx.db, retired.session_key, "user:discovery-test-user")

    start_lane!(ctx.db, retired.session_key)

    adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(), resident: true, advertised_model_ids: {:ok, ["from-ready-pid"]}}}
      )

    start_supervised!({CoordinatorStub, {adapter, self()}})
    config = gateway_config(ctx.catalog_base, ctx.db, 0)
    assert is_nil(Org.current_pointer(ctx.db, retired.session_key))

    assert Gateway.switchable_model_status(retired.session_key, ctx.db, config) == %{
             status: "unavailable",
             ids: []
           }

    assert is_nil(Org.current_pointer(ctx.db, retired.session_key))
    refute_receive :discovery_session_new
  end

  test "discovery rechecks active status before appending a new pointer", ctx do
    base = role_test_base("discovery-retired-during-create")
    learn_engineering_identity!(base)
    local = Placement.local_host_name()

    session =
      Org.create(ctx.db, %{
        session_key: "retired-during-discovery",
        owner_user_id: "discovery-test-user",
        display_name: "retired-during-discovery",
        origin: "user:discovery-test-user",
        archetype: "agentic-engineering.coder",
        host: local,
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    start_lane!(ctx.db, session.session_key)

    adapter =
      start_supervised!(
        {TuneAdapterStub,
         {self(),
          resident: true,
          on_new_session: fn ->
            Org.retire(ctx.db, session.session_key, "user:discovery-test-user")
          end}}
      )

    start_supervised!({CoordinatorStub, {adapter, self()}})
    config = gateway_config(base, ctx.db, 0)

    assert Gateway.switchable_model_status(session.session_key, ctx.db, config) == %{
             status: "unavailable",
             ids: []
           }

    assert_receive :discovery_session_new
    assert %{state: "retired"} = Org.get(ctx.db, session.session_key)
    assert is_nil(Org.current_pointer(ctx.db, session.session_key))
    assert_receive {:tune_session_closed, "review-created"}
  end

  test "discovery leaves a pointerless ephemeral session lane alive", ctx do
    create_session(ctx.db, "discovery-caller", "discovery-test-user")

    session =
      create_session(ctx.db, "discovery-helper", "discovery-test-user", "discovery-caller")

    assert {:ok, _} =
             DB.transaction(
               ctx.db,
               &Tightbeam.Ephemeral.stamp_in_txn(&1, session.session_key, "discovery-caller")
             )

    lane = start_lane!(ctx.db, session.session_key)
    adapter = start_supervised!({TuneAdapterStub, {self(), resident: true}})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    config = gateway_config(ctx.catalog_base, ctx.db, 0)
    assert is_nil(Org.current_pointer(ctx.db, session.session_key))

    assert Gateway.switchable_model_status(session.session_key, ctx.db, config) == %{
             status: "unavailable",
             ids: []
           }

    assert Process.alive?(lane)
    assert is_nil(Org.current_pointer(ctx.db, session.session_key))
    refute_receive :discovery_session_new
  end

  test "session status shows the latest turn refusal without claiming a running model", ctx do
    Archetypes.load!(role_test_base("session-status-refusal"))
    refusal = "Invalid value for config option model: future-model"

    assert {:ok, seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: "k1",
               message_id: "status-model-refusal",
               origin: "user:carla",
               prompt: "use future-model"
             })

    assert {:ok, %{seq: ^seq, owner_lease: lease}} = Ledger.claim_next(ctx.db, "k1", "test")
    assert :ok = Ledger.finish(ctx.db, seq, "failed", refusal, owner_lease: lease)

    status = Gateway.session_status("k1", ctx.db)
    assert status.lastTurnError == refusal
    assert status.runtimeStatus == "unknown"
    assert status.runningStatus == "not reported by claude"
    assert status.display.model == "unknown"
  end

  test "session_status marks setReasoning unsupported for a model with no effort tiers", ctx do
    Archetypes.load!(role_test_base("session-status-untiered"))

    Org.create(ctx.db, %{
      session_key: "k-untiered",
      display_name: "Untiered",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("claude-sonnet-4-6")
    })

    Org.append_pointer(ctx.db, "k-untiered", "status-untiered", "created")

    adapter =
      start_supervised!(
        {TuneAdapterStub, {self(), current_model: Model.new("claude-sonnet-4-6")}}
      )

    start_supervised!({CoordinatorStub, {adapter, self()}})

    status = Gateway.session_status("k-untiered", ctx.db)

    assert %{supported: false, reason: reason} = status.capabilities.setReasoning
    assert reason =~ "no effort tiers"
    assert status.capabilities.canChangeReasoning == false
  end

  test "unknown model status degrades and tune never composes it as a model ref", ctx do
    base_dir = role_test_base("unknown-model-status")
    Archetypes.load!(base_dir)
    Tightbeam.GuardGatewayFixture.make_model_unknown(ctx.db, "k1")

    status = Gateway.session_status("k1", ctx.db)

    assert status.display.model == "unknown"
    assert status.display.reasoningLevel == nil

    assert %{supported: false, reason: "current model is unknown"} =
             status.capabilities.setReasoning

    refute status.capabilities.canChangeReasoning

    candidate = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})
    tune = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["tune"]

    assert %{ok: false, code: "model_unknown"} =
             tune.(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_reasoning", reasoningLevel: "high"}
             })

    start_lane!(ctx.db, "k1")

    assert %{ok: true} =
             tune.(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_model", model: "claude-sonnet-4-6"}
             })

    assert Org.get(ctx.db, "k1").model == Model.new("claude-sonnet-4-6")
  end

  test "a ref emitted by modelCatalog.models round-trips through set_model", ctx do
    base_dir = role_test_base("catalog-ref-round-trip")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)

    Org.create(ctx.db, %{
      session_key: "k-round-trip",
      display_name: "Codex",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "codex",
      provider: "anthropic",
      model: Model.new("gpt-5.6-sol", effort: "medium")
    })

    adapter = start_supervised!({AdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    start_lane!(ctx.db, "k-round-trip")

    # The client sends modelCatalog.models[].ref back as the set_model value.
    emitted = Gateway.session_status("k-round-trip", ctx.db).modelCatalog.models
    terra_ref = Enum.find(emitted, &(&1.name == "GPT-5.6 Terra")).ref

    assert %{ok: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k-round-trip",
               params: %{setting: "set_model", model: terra_ref}
             })

    stored = Org.get(ctx.db, "k-round-trip").model
    assert {stored.family, stored.context} == {"gpt-5.6-terra", nil}
    assert stored.effort == nil
    assert Org.get(ctx.db, "k-round-trip").provider == "openai"
  end

  test "set_model accepts an arbitrary model id from the current harness catalog", ctx do
    base_dir = role_test_base("set-model-provider-offered")
    Archetypes.load!(base_dir)

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:conn_registry, ctx.registry)
      |> Map.put(:lane_manager, ctx.lane)

    provider_model = "provider-offered-model-x91"

    Org.create(ctx.db, %{
      session_key: "k-provider-offered",
      display_name: "Codex",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "codex",
      provider: "openai",
      model: Model.new("current-model", effort: "medium")
    })

    put_host_catalog("testhost", "codex", [])

    put_host_catalog_entry("testhost", "codex", %{
      family: provider_model,
      name: provider_model,
      display_name: provider_model,
      efforts: ["medium"],
      provider: :openai
    })

    adapter = start_supervised!({AdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})

    start_supervised!(%{
      id: :set_model_provider_offered_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    start_lane!(ctx.db, "k-provider-offered")

    offered =
      Gateway.session_status("k-provider-offered", ctx.db).modelCatalog.models
      |> Enum.find(&(&1.ref == provider_model))

    assert offered.name == provider_model

    assert %{ok: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k-provider-offered",
               params: %{setting: "set_model", model: offered.ref}
             })

    assert Org.get(ctx.db, "k-provider-offered").model == Model.new(provider_model)

    assert Org.get(ctx.db, "k-provider-offered").provider == "openai"
  end

  test "set_model with a bare model id omits the current effort tier", ctx do
    base_dir = role_test_base("set-model-bare-keeps-effort")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)

    Org.create(ctx.db, %{
      session_key: "k-codex",
      display_name: "Codex",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "codex",
      provider: "openai",
      model: Model.new("gpt-5.6-sol", effort: "xhigh")
    })

    adapter = start_supervised!({AdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    start_lane!(ctx.db, "k-codex")

    assert %{ok: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k-codex",
               params: %{setting: "set_model", model: "gpt-5.6-sol"}
             })

    assert Org.get(ctx.db, "k-codex").model == Model.new("gpt-5.6-sol")
  end

  test "set_model with a bare model id does not select a tier from the catalog",
       ctx do
    base_dir = role_test_base("set-model-bare-falls-back")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)

    Org.create(ctx.db, %{
      session_key: "k-codex-fallback",
      display_name: "Codex",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "codex",
      provider: "openai",
      model: Model.new("gpt-5.6-sol", effort: "xhigh")
    })

    adapter = start_supervised!({AdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    start_lane!(ctx.db, "k-codex-fallback")

    assert %{ok: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k-codex-fallback",
               params: %{setting: "set_model", model: "gpt-5.6-terra"}
             })

    assert Org.get(ctx.db, "k-codex-fallback").model == Model.new("gpt-5.6-terra")
  end

  test "set_model with a bare model id never fills medium from the catalog",
       ctx do
    base_dir = role_test_base("set-model-bare-prefers-medium")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)

    Org.create(ctx.db, %{
      session_key: "k-codex-medium",
      display_name: "Codex",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "codex",
      provider: "openai",
      model: Model.new("gpt-5.6-nano", effort: "turbo")
    })

    adapter = start_supervised!({AdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    start_lane!(ctx.db, "k-codex-medium")

    assert %{ok: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k-codex-medium",
               params: %{setting: "set_model", model: "gpt-5.6-sol"}
             })

    assert Org.get(ctx.db, "k-codex-medium").model == Model.new("gpt-5.6-sol")
  end

  test "set_model with a bare model id switching to an untiered model drops the effort qualifier",
       ctx do
    base_dir = role_test_base("set-model-bare-to-untiered")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)

    Org.create(ctx.db, %{
      session_key: "k-codex-untiered",
      display_name: "Codex",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "codex",
      provider: "openai",
      model: Model.new("gpt-5.6-sol", effort: "high")
    })

    adapter = start_supervised!({AdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    start_lane!(ctx.db, "k-codex-untiered")

    assert %{ok: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k-codex-untiered",
               params: %{setting: "set_model", model: "gpt-5.6-classic"}
             })

    assert Org.get(ctx.db, "k-codex-untiered").model == Model.new("gpt-5.6-classic")
  end

  # Renamed with the shape it now tests. There is no bracketed ref to be
  # backward-compatible WITH: an explicit effort arrives as its own field and
  # is honoured as given, never composed over.
  test "set_model honours an explicitly named effort rather than composing one", ctx do
    base_dir = role_test_base("set-model-explicit-effort")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)

    Org.create(ctx.db, %{
      session_key: "k-codex-full-ref",
      display_name: "Codex",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "codex",
      provider: "openai",
      model: Model.new("gpt-5.6-sol", effort: "medium")
    })

    adapter = start_supervised!({AdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    start_lane!(ctx.db, "k-codex-full-ref")

    assert %{ok: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k-codex-full-ref",
               params: %{setting: "set_model", model: "gpt-5.6-sol", effort: "low"}
             })

    assert Org.get(ctx.db, "k-codex-full-ref").model == Model.new("gpt-5.6-sol", effort: "low")
  end

  test "set_reasoning composes the current model with the newly selected effort tier", ctx do
    base_dir = role_test_base("set-reasoning")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)

    Org.create(ctx.db, %{
      session_key: "k-codex-reasoning",
      display_name: "Codex",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "codex",
      provider: "openai",
      model: Model.new("gpt-5.6-sol", effort: "medium")
    })

    adapter = start_supervised!({AdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    start_lane!(ctx.db, "k-codex-reasoning")

    assert %{ok: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k-codex-reasoning",
               params: %{setting: "set_reasoning", reasoningLevel: "xhigh"}
             })

    assert Org.get(ctx.db, "k-codex-reasoning").model == Model.new("gpt-5.6-sol", effort: "xhigh")
  end

  test "set_reasoning passes an unlisted effort to the harness", ctx do
    base_dir = role_test_base("set-reasoning-invalid")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    adapter = start_supervised!({AdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    start_lane!(ctx.db, "k1")

    assert %{ok: true} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_reasoning", reasoningLevel: "nonexistent"}
             })

    assert Org.get(ctx.db, "k1").model.effort == "nonexistent"
  end

  test "set_reasoning refuses an unresolved retained Pi provider before runtime mutation", ctx do
    Application.put_env(:tightbeam, :registry_routes, true)
    base_dir = role_test_base("retained-pi-reasoning")
    Archetypes.load!(base_dir)
    ensure_global_registry()
    host = Placement.local_host_name()
    Org.set_host(ctx.db, "k1", host)
    Org.set_harness(ctx.db, "k1", "pi", "local_openai", Model.new("legacy-model", effort: "low"))
    put_host_catalog(host, "pi", [])

    adapter = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    start_lane!(ctx.db, "k1")
    before = Org.get(ctx.db, "k1")
    pointer = Org.current_pointer(ctx.db, "k1")
    counts = spawn_creation_counts(ctx.db)

    config = gateway_config(base_dir, ctx.db, 0)

    assert %{ok: false, code: "invalid_provider"} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_reasoning", reasoningLevel: "medium"}
             })

    assert Org.get(ctx.db, "k1") == before
    assert Org.current_pointer(ctx.db, "k1") == pointer
    assert spawn_creation_counts(ctx.db) == counts
    refute_received {:ensure_lane_quiet, "k1"}
    refute_received {:adapter_key, _key}
    refute_received {:candidate_created, _sid, _model}
  end

  test "cancel addresses the overridden adapter key", ctx do
    base_dir = role_test_base("override-cancel")
    put_skill!(base_dir, "review", "# Review")
    base = Archetypes.load!(base_dir)["default"]

    {:ok, overrides} =
      Archetypes.normalize_overrides(base_dir, base, %{"skills_add" => ["review"]})

    config = gateway_config(base_dir, ctx.db, 0)
    identity_name = Placement.identity_name(config, base, overrides, :claude)
    Org.set_identity(ctx.db, "k1", overrides, identity_name)
    Org.append_pointer(ctx.db, "k1", "cancel-session", "created")

    task_sup = start_supervised!({Task.Supervisor, name: :override_cancel_tasks})

    start_supervised!(%{
      id: :override_cancel_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    adapter = start_supervised!({AdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})

    assert :appended =
             Gateway.deliver_prompt("k1", "user:carla", "cancel me",
               db: ctx.db,
               conn_registry: ctx.registry,
               lane_manager: ctx.lane
             )

    parent = self()

    lane =
      start_supervised!(
        {Tightbeam.SessionLane,
         session_key: "k1",
         db: ctx.db,
         task_sup: task_sup,
         runner: fn _turn ->
           send(parent, :cancel_runner_started)
           receive do: (:never -> {:ok, %{}})
         end}
      )

    barrier_lane_started(lane)
    assert_receive :cancel_runner_started

    assert %{ok: true} =
             Gateway.handlers(config)["cancel"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{}
             })

    assert_receive {:adapter_key, {:claude, "shared", "testhost"}}
    assert Process.alive?(lane)

    # The handler publishes the canceled turn itself; no later sweep is needed.
    assert {:ok, [["canceled", published_at]]} =
             DB.query(ctx.db, "SELECT status,publishedAt FROM turns ORDER BY seq DESC LIMIT 1")

    assert is_integer(published_at)
  end

  test "assignment opener stop uses the cancel handler and drains the holder queue", ctx do
    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt)
        VALUES('asg_gateway_stop','gateway stop','k1','carla',1)
        """
      )

    {:ok, current_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m_gateway_stop_current",
        origin: "user:carla",
        prompt: "current",
        assignment_id: "asg_gateway_stop"
      })

    {:ok, _replacement_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m_gateway_stop_replacement",
        origin: "user:carla",
        prompt: "replacement",
        assignment_id: "asg_gateway_stop"
      })

    Org.append_pointer(ctx.db, "k1", "acp-session-stop", "created")
    conn = start_supervised!({CancelConnStub, self()})
    adapter = start_supervised!({CancelAdapterStub, conn})
    coordinator = start_supervised!({CancelCoordinatorStub, {self(), adapter}})
    ensure_global_registry()
    parent = self()

    lane =
      start_lane!(ctx.db, "k1", fn turn ->
        send(parent, {:assignment_stop_started, turn.seq, turn.session_key, turn.prompt, self()})

        if turn.prompt == "current" do
          receive do
            :graceful_cancel -> {:error, :canceled}
          end
        else
          {:ok, %{}}
        end
      end)

    barrier_lane_started(lane)
    assert_receive {:assignment_stop_started, ^current_seq, "k1", "current", task_pid}

    handler =
      Gateway.handlers(%{db: ctx.db, adapter_coordinator: coordinator})["cancel"]

    result =
      handler.(%{
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: nil,
        params: %{
          assignment_id: "asg_gateway_stop",
          reason: "replacement is waiting"
        }
      })

    assert result == %{
             ok: true,
             assignment_id: "asg_gateway_stop",
             session_key: "k1",
             turn_seq: current_seq,
             acp_cancel: :unconfirmed
           }

    assert_receive {:cancel_adapter_for, _adapter_key}
    assert_receive {:acp_session_cancel, "acp-session-stop"}
    assert Process.alive?(task_pid)
    send(task_pid, :graceful_cancel)

    assert_receive {:assignment_stop_started, _replacement_seq, "k1", "replacement",
                    _replacement_pid}

    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)

    assert {:ok, [["canceled", stopped_published_at]]} =
             DB.query(ctx.db, "SELECT status,publishedAt FROM turns WHERE seq=?1", [current_seq])

    # The stop handler publishes the canceled turn itself; no later sweep is needed.
    assert is_integer(stopped_published_at)

    assert [
             %{
               detail: detail
             }
           ] =
             Enum.filter(EventLog.lifecycle_events(ctx.db), fn event ->
               event.kind == "assignment_turn_stopped"
             end)

    assert JSON.decode!(detail) == %{
             "assignmentId" => "asg_gateway_stop",
             "actor" => "user:carla",
             "reason" => "replacement is waiting"
           }
  end

  test "cancel stays durable and the lane alive when the adapter is dead", ctx do
    base_dir = role_test_base("dead-adapter-cancel")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    Org.append_pointer(ctx.db, "k1", "dead-session", "created")
    task_sup = start_supervised!({Task.Supervisor, name: :dead_cancel_tasks})
    ensure_global_registry()

    {dead_adapter, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^dead_adapter, :normal}
    start_supervised!({CoordinatorStub, dead_adapter})

    assert :appended =
             Gateway.deliver_prompt("k1", "user:carla", "cancel dead adapter",
               db: ctx.db,
               conn_registry: ctx.registry,
               lane_manager: ctx.lane
             )

    parent = self()

    lane =
      start_supervised!(
        {Tightbeam.SessionLane,
         session_key: "k1",
         db: ctx.db,
         task_sup: task_sup,
         runner: fn _turn ->
           send(parent, :dead_adapter_runner_started)
           receive do: (:never -> {:ok, %{}})
         end}
      )

    barrier_lane_started(lane)
    assert_receive :dead_adapter_runner_started

    assert %{ok: true} =
             Gateway.handlers(config)["cancel"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{}
             })

    assert Process.alive?(lane)

    assert {:ok, [["canceled"]]} =
             DB.query(ctx.db, "SELECT status FROM turns ORDER BY seq DESC LIMIT 1")
  end

  test "cancel commits before a slow adapter and leaves the lane alive", ctx do
    base_dir = role_test_base("slow-adapter-cancel")
    Archetypes.load!(base_dir)
    config = gateway_config(base_dir, ctx.db, 0)
    Org.append_pointer(ctx.db, "k1", "slow-session", "created")
    task_sup = start_supervised!({Task.Supervisor, name: :slow_cancel_tasks})
    ensure_global_registry()
    adapter = start_supervised!({SlowConnAdapterStub, self()})
    start_supervised!({CoordinatorStub, adapter})

    assert :appended =
             Gateway.deliver_prompt("k1", "user:carla", "cancel slow adapter",
               db: ctx.db,
               conn_registry: ctx.registry,
               lane_manager: ctx.lane
             )

    parent = self()

    lane =
      start_supervised!(
        {Tightbeam.SessionLane,
         session_key: "k1",
         db: ctx.db,
         task_sup: task_sup,
         runner: fn _turn ->
           send(parent, :slow_adapter_runner_started)
           receive do: (:never -> {:ok, %{}})
         end}
      )

    barrier_lane_started(lane)
    assert_receive :slow_adapter_runner_started

    cancel =
      Task.async(fn ->
        Gateway.handlers(config)["cancel"].(%{
          origin: "user:carla",
          session_key: "k1",
          params: %{}
        })
      end)

    assert_receive {:cancel_conn_waiting, ^adapter}

    assert {:ok, [["canceled"]]} =
             DB.query(ctx.db, "SELECT status FROM turns ORDER BY seq DESC LIMIT 1")

    assert Process.alive?(lane)

    send(adapter, :release_cancel_conn)
    assert %{ok: true} = Task.await(cancel)
  end

  test "role verbs record mutations from session, user and process callers", ctx do
    {:pending, _} =
      Devices.pair(ctx.db, %{
        device_id: "other-device",
        claimed_name: "Other",
        platform: nil,
        model: nil
      })

    other = create_session(ctx.db, "agent:other", "other")
    other_second = create_session(ctx.db, "agent:other-second", "other")
    handlers = Gateway.handlers(gateway_config("/tmp", ctx.db, 0))

    assert %{role: %{owner_user_id: "carla"}} =
             handlers["role-create"].(%{
               origin: "user:carla",
               params: %{name: "carla-office"}
             })

    Roles.create!(ctx.db, "other-office", "other", other.session_key)

    process = %{origin: "process:cron", principal: {:process, "cron"}}

    assert %{role: %{owner_user_id: "carla"}} =
             handlers["role-create"].(
               Map.put(process, :params, %{name: "process-office", owner_user_id: "carla"})
             )

    assert %{role: %{bound_session_key: "k1"}} =
             handlers["role-bind"].(
               Map.put(process, :params, %{name: "process-office", session_key: "k1"})
             )

    assert %{removed: "process-office"} =
             handlers["role-rm"].(Map.put(process, :params, %{name: "process-office"}))

    assert %{role: %{bound_session_key: "agent:other"}} =
             handlers["role-bind"].(%{
               origin: "user:other",
               params: %{name: "carla-office", session_key: other.session_key}
             })

    assert %{role: %{owner_user_id: "other", bound_session_key: "k1"}} =
             handlers["role-create"].(%{
               origin: "user:other",
               params: %{name: "foreign-binding", bind: "k1"}
             })

    assert %{role: %{bound_session_key: "k1"}} =
             handlers["role-bind"].(%{
               origin: "user:other",
               params: %{name: "other-office", session_key: "k1"}
             })

    assert %{role: %{bound_session_key: "agent:other-second"}} =
             handlers["role-bind"].(%{
               origin: "user:other",
               params: %{name: "other-office", session_key: other_second.session_key}
             })

    Roles.create!(ctx.db, "other-remove", "other", nil)

    assert %{removed: "other-remove"} =
             handlers["role-rm"].(%{
               origin: "user:other",
               params: %{name: "other-remove"}
             })

    assert %{role: %{bound_session_key: "k1"}} =
             handlers["role-bind"].(%{
               origin: "user:carla",
               params: %{name: "other-office", session_key: "k1"}
             })

    assert %{removed: "other-office"} =
             handlers["role-rm"].(%{origin: "user:carla", params: %{name: "other-office"}})

    assert %{roles: roles} = handlers["role-list"].(%{origin: "process:cron", params: %{}})

    assert Enum.any?(
             roles,
             &(&1.name == "carla-office" and
                 &1.fallback_target == Org.personal_session_key("carla"))
           )
  end

  test "role-bind moves one office and preserves traffic and historical references", ctx do
    owner = Org.get(ctx.db, "k1").owner_user_id
    old = create_session(ctx.db, "agent:old-holder", owner)
    old_key = old.session_key
    successor = create_session(ctx.db, "agent:successor", owner)
    inactive = create_session(ctx.db, "agent:inactive-target", owner)

    assert {:ok, []} =
             DB.query(ctx.db, "UPDATE sessions SET handle = ?2 WHERE sessionKey = ?1", [
               old_key,
               "office-a"
             ])

    Org.retire(ctx.db, inactive.session_key, "user:#{owner}", 1_000)

    Roles.create!(ctx.db, "office-a", owner, old.session_key)
    Roles.create!(ctx.db, "office-b", owner, old.session_key)

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt) VALUES(?1,?2,?3,?3,?4)",
               [
                 "example-office-history",
                 "Office history",
                 owner,
                 System.system_time(:millisecond)
               ]
             )

    prior_artifact =
      Tightbeam.Artifacts.record(ctx.db, %{
        principal: {:session, old.session_key},
        session_key: old.session_key,
        params: %{
          kind: "report",
          title: "Earlier office work",
          origin_path: "reports/earlier-office-work.md",
          work_item_id: "example-office-history"
        }
      })

    assert prior_artifact.created_by_session == old.session_key

    handlers = Gateway.handlers(gateway_config("/tmp", ctx.db, 0))
    future = System.system_time(:millisecond) + 60_000

    scheduled_before =
      handlers["wake"].(%{
        origin: "user:#{owner}",
        principal: {:user, owner},
        session_key: old.session_key,
        target_role: "office-a",
        role_fallback: false,
        params: %{prompt: "scheduled before rebinding", at: future}
      })

    assignment_before =
      handlers["assign"].(%{
        origin: "user:#{owner}",
        principal: {:user, owner},
        session_key: old.session_key,
        target_role: "office-a",
        role_fallback: false,
        params: %{subject: "Existing office assignment"}
      })

    assert %{id: assignment_id} = assignment_before

    assert %{attest: %{id: attest_id}} =
             handlers["attest"].(%{
               origin: "agent:office-a",
               principal: {:session, old.session_key},
               session_key: old.session_key,
               params: %{assignment_id: assignment_id, kind: "progress", note: "Before rebinding"}
             })

    {:appended, prior_turn_message} =
      Tightbeam.Projection.append(ctx.db, %{
        session_key: old.session_key,
        role: "assistant",
        content: "Turn resolved before rebinding",
        timestamp: System.system_time(:millisecond),
        sender: "agent:office-a"
      })

    assert {:ok, turn_seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: old.session_key,
               message_id: prior_turn_message.id,
               origin: "agent:office-a",
               prompt: prior_turn_message.content,
               role_ref: "office-a"
             })

    Org.retire(ctx.db, old.session_key, "user:#{owner}", 1_000)
    assert Org.get(ctx.db, old.session_key).state == "retired"

    assert %{role: %{bound_session_key: new_key}} =
             handlers["role-bind"].(%{
               origin: "user:#{owner}",
               principal: {:user, owner},
               params: %{name: "office-a", session_key: successor.session_key}
             })

    assert new_key == successor.session_key
    assert Roles.get(ctx.db, "office-b").bound_session_key == old.session_key
    assert {:ok, ^new_key, false} = Tightbeam.Origin.resolve_agent(ctx.db, "office-a")

    scheduled_after =
      handlers["wake"].(%{
        origin: "user:#{owner}",
        principal: {:user, owner},
        session_key: new_key,
        target_role: "office-a",
        role_fallback: false,
        params: %{prompt: "scheduled after rebinding", at: future}
      })

    for wake <- [scheduled_before, scheduled_after] do
      stored_wake = Wakes.get(ctx.db, wake.wake_id)

      assert {:ok, {^new_key, "office-a", false}} =
               DB.transaction(ctx.db, fn txn ->
                 Gateway.delivery_target(txn, stored_wake.session_key, %{
                   target_role: stored_wake.target_role
                 })
               end)
    end

    assert Org.get(ctx.db, old.session_key).handle == "office-a"

    assert Tightbeam.Artifacts.get(ctx.db, prior_artifact.artifact_id).created_by_session ==
             old.session_key

    assert Wakes.get(ctx.db, scheduled_before.wake_id).session_key == old.session_key
    assert Wakes.get(ctx.db, scheduled_before.wake_id).target_role == "office-a"

    assert {:ok, [[^old_key, "office-a"]]} =
             DB.query(
               ctx.db,
               "SELECT holderKey, holderRole FROM assignments WHERE id = ?1",
               [assignment_id]
             )

    assert {:ok, [[^old_key]]} =
             DB.query(ctx.db, "SELECT bySession FROM attests WHERE id = ?1", [attest_id])

    assert {:ok, [[^old_key, "office-a"]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey, roleRef FROM turns WHERE seq = ?1",
               [turn_seq]
             )

    assert %{id: new_assignment_id} =
             handlers["assign"].(%{
               origin: "user:#{owner}",
               principal: {:user, owner},
               session_key: new_key,
               target_role: "office-a",
               role_fallback: false,
               params: %{subject: "Successor office assignment"}
             })

    assert %{attest: %{id: successor_attest_id}} =
             handlers["attest"].(%{
               origin: "agent:office-a",
               principal: {:session, new_key},
               session_key: new_key,
               params: %{
                 assignment_id: new_assignment_id,
                 kind: "progress",
                 note: "Act through the rebound office"
               }
             })

    assert {:ok, [[^new_key]]} =
             DB.query(ctx.db, "SELECT bySession FROM attests WHERE id = ?1", [successor_attest_id])

    assert {:ok, [[^new_key, "office-a"]]} =
             DB.query(
               ctx.db,
               "SELECT holderKey, holderRole FROM assignments WHERE id = ?1",
               [new_assignment_id]
             )

    assert %{code: "unknown_session"} =
             handlers["role-bind"].(%{
               origin: "user:#{owner}",
               principal: {:user, owner},
               params: %{name: "office-a", session_key: inactive.session_key}
             })

    assert Roles.get(ctx.db, "office-a").bound_session_key == new_key

    Org.retire(ctx.db, new_key, "user:#{owner}", 1_000)

    assert Org.get(ctx.db, new_key).state == "retired"
    assert Roles.get(ctx.db, "office-a").bound_session_key == new_key
    assert Roles.get(ctx.db, "office-b").bound_session_key == old.session_key
  end

  test "set_host denies on workdir sync failure and leaves Org unchanged", ctx do
    base_dir = move_test_base(ctx.db, "failure")
    source = test_workdir(base_dir, "k1")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "memory.md"), "keep")

    sh = fn command ->
      if hd(command) == "rsync",
        do: {"copy failed", 23},
        else: successful_readiness_probe(command)
    end

    tune = Gateway.handlers(gateway_config(base_dir, ctx.db, 0) |> Map.put(:sh, sh))["tune"]

    result =
      tune.(%{
        origin: "user:carla",
        session_key: "k1",
        params: %{setting: "set_host", host: "worker"}
      })

    assert %{code: "workdir_move_failed", message: message} = result
    assert message =~ "exit 23"
    assert Org.get(ctx.db, "k1").host == "testhost"
  end

  test "set_host proceeds when the source workdir is missing", ctx do
    base_dir = move_test_base(ctx.db, "missing")
    parent = self()

    sh = fn command ->
      if hd(command) == "rsync", do: send(parent, {:unexpected_command, command})
      successful_readiness_probe(command)
    end

    tune = Gateway.handlers(gateway_config(base_dir, ctx.db, 0) |> Map.put(:sh, sh))["tune"]

    assert tune.(%{
             origin: "user:carla",
             session_key: "k1",
             params: %{setting: "set_host", host: "worker"}
           }) == %{ok: true, host: "worker"}

    assert Org.get(ctx.db, "k1").host == "worker"
    refute_received {:unexpected_command, _}
  end

  test "a disabled Antigravity host move never contacts a satellite under either registry flag",
       ctx do
    previous = Application.fetch_env(:tightbeam, :registry_routes)
    base_dir = move_test_base(ctx.db, "antigravity-local-only")

    on_exit(fn ->
      File.rm_rf!(base_dir)

      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :registry_routes, value)
        :error -> Application.delete_env(:tightbeam, :registry_routes)
      end
    end)

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE sessions SET harness='antigravity',provider='antigravity' WHERE sessionKey='k1'"
             )

    source = test_workdir(base_dir, "k1")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "memory.md"), "keep")
    sh = fn command -> flunk("remote Antigravity move invoked #{inspect(command)}") end
    tune = Gateway.handlers(gateway_config(base_dir, ctx.db, 0) |> Map.put(:sh, sh))["tune"]

    for routes? <- [false, true] do
      Application.put_env(:tightbeam, :registry_routes, routes?)

      assert %{code: "antigravity_interactive_disabled"} =
               tune.(%{
                 origin: "user:carla",
                 session_key: "k1",
                 params: %{setting: "set_host", host: "worker"}
               })

      assert Org.get(ctx.db, "k1").host == "testhost"
      assert File.read!(Path.join(source, "memory.md")) == "keep"
    end
  end

  test "Antigravity move refusal preserves the source session file and skips copying it", ctx do
    base_dir = move_test_base(ctx.db, "antigravity-rebind-refusal")
    on_exit(fn -> File.rm_rf!(base_dir) end)

    for {key, value} <- [
          registry_routes: false,
          antigravity_interactive: true,
          antigravity_cli: "/provisioned/agy",
          antigravity_native_home: "/provisioned/native"
        ] do
      previous = Application.fetch_env(:tightbeam, key)
      Application.put_env(:tightbeam, key, value)

      on_exit(fn ->
        case previous do
          {:ok, original} -> Application.put_env(:tightbeam, key, original)
          :error -> Application.delete_env(:tightbeam, key)
        end
      end)
    end

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE sessions SET harness='antigravity',provider='antigravity' WHERE sessionKey='k1'"
             )

    source = test_workdir(base_dir, "k1")
    destination_fixture = Path.join(base_dir, "destination-fixture")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "memory.md"), "fixture workspace")
    File.write!(Path.join(source, ".tightbeam-session"), "synthetic session fixture")

    test_pid = self()

    run = fn
      ["rsync" | _] = argv ->
        send(test_pid, {:move_rsync, argv})
        File.mkdir_p!(destination_fixture)
        File.cp!(Path.join(source, "memory.md"), Path.join(destination_fixture, "memory.md"))

        unless "--exclude=/.tightbeam-session" in argv do
          File.cp!(
            Path.join(source, ".tightbeam-session"),
            Path.join(destination_fixture, ".tightbeam-session")
          )
        end

        {"", 0}

      ["ssh" | _] = argv ->
        cond do
          "'probe'" in argv -> {~s({"version":"1.5.22"}), 0}
          "mkdir" in argv -> {"", 0}
          true -> flunk("Unexpected move command: #{inspect(argv)}")
        end
    end

    stream = fn host, action, request ->
      send(
        test_pid,
        {:move_verification, host, action, request.cwd,
         File.exists?(Path.join(source, ".tightbeam-session")),
         File.exists?(Path.join(destination_fixture, "memory.md"))}
      )

      {:error, :unverified_antigravity_target}
    end

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:sh, run)
      |> Map.put(:harness_target_overrides, %{stream: stream})

    tune = Gateway.handlers(config)["tune"]

    assert %{
             code: "workdir_move_failed",
             message: "Antigravity could not clean the moved workspace."
           } =
             tune.(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_host", host: "worker"}
             })

    assert_received {:move_rsync, argv}
    assert "--exclude=/.tightbeam-session" in argv

    assert_received {:move_verification, "worker", "discard_identity_hook", _destination, true,
                     true}

    assert File.read!(Path.join(destination_fixture, "memory.md")) == "fixture workspace"
    assert Org.get(ctx.db, "k1").host == "testhost"
    assert File.exists?(Path.join(source, ".tightbeam-session"))
    refute File.exists?(Path.join(destination_fixture, ".tightbeam-session"))
  end

  test "registered Antigravity onboarding provisions only an opted-in native begin", ctx do
    base_dir = move_test_base(ctx.db, "antigravity-onboarding")
    on_exit(fn -> File.rm_rf!(base_dir) end)

    for key <- [:antigravity_interactive, :antigravity_cli, :antigravity_native_home] do
      previous = Application.fetch_env(:tightbeam, key)
      Application.delete_env(:tightbeam, key)

      on_exit(fn ->
        case previous do
          {:ok, original} -> Application.put_env(:tightbeam, key, original)
          :error -> Application.delete_env(:tightbeam, key)
        end
      end)
    end

    %{binary: binary, home: home} = Tightbeam.Harness.Antigravity.managed_paths("/remote/tb")
    parent = self()

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:harness_target_overrides, %{
        antigravity_provision: fn "worker", %{binary: ^binary, home: ^home} ->
          send(parent, :antigravity_provisioned)
          {:ok, %{}}
        end
      })
      |> Map.put(:sh, fn argv ->
        assert "worker" in argv
        {~s({"version":"1.5.22"}), 0}
      end)

    onboard = Gateway.handlers(config)["onboard"]

    call = %{
      origin: "user:carla",
      params: %{provider: "antigravity", machine: "worker", phase: "begin", kind: "subscription"}
    }

    assert Tightbeam.Harness.onboarding_provider("antigravity") ==
             {:antigravity, "antigravity-native-login"}

    assert %{code: "antigravity_interactive_disabled"} = onboard.(call)
    refute_received :antigravity_provisioned

    Application.put_env(:tightbeam, :antigravity_interactive, true)

    assert %{code: "invalid_message"} = onboard.(put_in(call.params.phase, "finish"))
    refute_received :antigravity_provisioned

    assert %{status: "native_login", machine: "worker", binary: ^binary, home: ^home} =
             onboard.(call)

    assert_received :antigravity_provisioned
  end

  test "an opted-in Antigravity move with an incomplete override refuses before SSH", ctx do
    base_dir = move_test_base(ctx.db, "antigravity-incomplete-configuration")
    on_exit(fn -> File.rm_rf!(base_dir) end)

    for {key, value} <- [
          registry_routes: false,
          antigravity_interactive: true,
          antigravity_cli: "/fixture/agy",
          antigravity_native_home: nil
        ] do
      previous = Application.fetch_env(:tightbeam, key)
      Application.put_env(:tightbeam, key, value)

      on_exit(fn ->
        case previous do
          {:ok, original} -> Application.put_env(:tightbeam, key, original)
          :error -> Application.delete_env(:tightbeam, key)
        end
      end)
    end

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE sessions SET harness='antigravity',provider='antigravity' WHERE sessionKey='k1'"
             )

    sh = fn command -> flunk("Incomplete Antigravity move invoked #{inspect(command)}") end
    tune = Gateway.handlers(gateway_config(base_dir, ctx.db, 0) |> Map.put(:sh, sh))["tune"]

    assert %{code: "unverified_antigravity_runtime"} =
             tune.(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_host", host: "worker"}
             })

    assert Org.get(ctx.db, "k1").host == "testhost"
  end

  test "Antigravity admits satellite turns of every origin behind the opt-in",
       ctx do
    for {key, value} <- [
          antigravity_interactive: true,
          antigravity_cli: "/provisioned/agy",
          antigravity_native_home: "/provisioned/native"
        ] do
      previous = Application.fetch_env(:tightbeam, key)
      Application.put_env(:tightbeam, key, value)

      on_exit(fn ->
        case previous do
          {:ok, original} -> Application.put_env(:tightbeam, key, original)
          :error -> Application.delete_env(:tightbeam, key)
        end
      end)
    end

    session = %{harness: "antigravity", host: "worker"}

    direct = %{
      origin: "user:carla",
      trigger_source: "human",
      direct_device_post: true,
      wake_id: nil,
      assignment_id: nil,
      job_ref: nil,
      request_ref: nil
    }

    background = [
      %{direct | direct_device_post: false},
      %{direct | wake_id: "fixture-wake"},
      %{direct | assignment_id: "fixture-assignment"}
    ]

    for turn <- [direct | background] do
      assert :ok = Gateway.admit_turn_route(ctx.db, session, turn)
    end

    Application.delete_env(:tightbeam, :antigravity_native_home)

    assert {:error, %{code: "harness_route_disabled", message: message}} =
             Gateway.admit_turn_route(ctx.db, session, direct)

    assert message =~ "requires a configured runtime and native profile"

    Application.put_env(:tightbeam, :antigravity_native_home, "/provisioned/native")
    Application.put_env(:tightbeam, :antigravity_interactive, false)

    assert {:error, %{code: "harness_route_disabled"}} =
             Gateway.admit_turn_route(ctx.db, session, direct)

    for turn <- background do
      assert {:error, %{code: "harness_route_disabled", message: message}} =
               Gateway.admit_turn_route(ctx.db, session, turn)

      assert message =~ "Antigravity is not enabled on this gateway."
    end
  end

  test "parked Antigravity still notifies a sender while keeping the original prompt", ctx do
    assert {:ok, []} =
             DB.query(
               ctx.db,
               "UPDATE sessions SET harness='antigravity',provider='antigravity' WHERE sessionKey='k1'"
             )

    assert {:ok, :no_launch} =
             HarnessProcess.begin_park(ctx.db, {:antigravity, "shared", "testhost"})

    assert :appended =
             Gateway.deliver_prompt("k1", "session:k1", "keep this prompt",
               db: ctx.db,
               conn_registry: ctx.registry
             )

    assert {:ok, [[prompt]]} =
             DB.query(
               ctx.db,
               "SELECT prompt FROM wakes WHERE wakeId LIKE 'w_unresponsive_%' AND sessionKey='k1'"
             )

    assert prompt =~ "the recipient's harness is parked"
    assert prompt =~ "The original message remains queued."
  end

  test "set_host readiness denial leaves Org unchanged", ctx do
    base_dir = move_test_base(ctx.db, "readiness-denial")

    sh = fn command ->
      if String.contains?(List.last(command), "test -f"),
        do: {"", 1},
        else: successful_readiness_probe(command)
    end

    tune = Gateway.handlers(gateway_config(base_dir, ctx.db, 0) |> Map.put(:sh, sh))["tune"]

    assert %{code: "host_unready", message: message} =
             tune.(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_host", host: "worker"}
             })

    assert message =~ "Tightbeam has no credential for anthropic on worker"
    assert Org.get(ctx.db, "k1").host == "testhost"
  end

  test "set_host refuses a Pi local route without exact destination evidence", ctx do
    Application.put_env(:tightbeam, :registry_routes, true)
    base_dir = move_test_base(ctx.db, "pi-unresolved-destination")
    on_exit(fn -> File.rm_rf!(base_dir) end)
    source = test_workdir(base_dir, "k1")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "memory.md"), "keep")
    put_host_catalog("worker", "pi", [])
    parent = self()
    adapter = Tightbeam.Harness.Pi

    sh = fn command ->
      script = Enum.join(command, " ")

      cond do
        hd(command) == "rsync" ->
          send(parent, :workspace_move)
          {"", 0}

        String.contains?(script, "/#{adapter.install_package()}/package.json") ->
          {JSON.encode!(%{"version" => adapter.adapter_version()}), 0}

        String.contains?(script, "/auth.json") ->
          send(parent, :default_credential_checked)
          {"", 0}

        String.contains?(script, "/pi-local/providers/") ->
          {"", 65}

        true ->
          {"", 0}
      end
    end

    tune = Gateway.handlers(gateway_config(base_dir, ctx.db, 0) |> Map.put(:sh, sh))["tune"]

    for family <- ["legacy-model", "spark/model"] do
      Org.set_harness(ctx.db, "k1", "pi", "local_openai", Model.new(family))
      before = Org.get(ctx.db, "k1")

      assert %{code: "invalid_provider"} =
               tune.(%{
                 origin: "user:carla",
                 session_key: "k1",
                 params: %{setting: "set_host", host: "worker"}
               })

      assert Org.get(ctx.db, "k1") == before
      assert File.read!(Path.join(source, "memory.md")) == "keep"
      refute_received :workspace_move
      refute_received :default_credential_checked
    end
  end

  test "a host move of a legacy Pi local session is refused only with registry routes", ctx do
    base_dir = move_test_base(ctx.db, "pi-legacy-provider")
    on_exit(fn -> File.rm_rf!(base_dir) end)
    source = test_workdir(base_dir, "k1")
    File.mkdir_p!(source)
    File.write!(Path.join(source, "memory.md"), "keep")
    model = Model.new("spark/model")
    put_host_catalog("worker", "pi", [{model.family, [], :local_openai}])
    parent = self()
    adapter = Tightbeam.Harness.Pi

    sh = fn command ->
      script = Enum.join(command, " ")

      cond do
        hd(command) == "rsync" ->
          send(parent, :workspace_move)
          {"", 0}

        String.contains?(script, "/#{adapter.install_package()}/package.json") ->
          {JSON.encode!(%{"version" => adapter.adapter_version()}), 0}

        true ->
          {"", 0}
      end
    end

    tune = Gateway.handlers(gateway_config(base_dir, ctx.db, 0) |> Map.put(:sh, sh))["tune"]

    move = %{
      origin: "user:carla",
      session_key: "k1",
      params: %{setting: "set_host", host: "worker"}
    }

    # A session written before registry routes records the adapter default.
    Org.set_harness(ctx.db, "k1", "pi", "opencode_go", model)
    before = Org.get(ctx.db, "k1")

    Application.put_env(:tightbeam, :registry_routes, true)
    assert %{code: "invalid_provider"} = tune.(move)
    assert Org.get(ctx.db, "k1") == before
    refute_received :workspace_move

    Application.put_env(:tightbeam, :registry_routes, false)
    assert tune.(move) == %{ok: true, host: "worker"}
    assert_received :workspace_move

    assert %{host: "worker", harness: "pi", provider: "opencode_go", model: ^model} =
             Org.get(ctx.db, "k1")
  end

  test "set_harness readiness denial leaves Org unchanged", ctx do
    base_dir = role_test_base("harness-unready", false)
    start_lane!(ctx.db, "k1")
    tune = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["tune"]
    before = Org.get(ctx.db, "k1")

    assert %{code: "host_unready", message: message} =
             tune.(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{
                 setting: "set_harness",
                 harness: "codex",
                 model: "gpt-5.6-sol",
                 effort: "medium"
               }
             })

    assert message =~ "Tightbeam has no credential for openai on testhost"
    assert Org.get(ctx.db, "k1") == before
  end

  test "model-free session-control round trip uses each destination harness default", ctx do
    base_dir = role_test_base("harness-destination-default-round-trip")
    codex_auth = Tightbeam.Homes.home_path(base_dir, "testhost", :codex)
    File.mkdir_p!(codex_auth)
    File.write!(Path.join(codex_auth, "auth.json"), "test-token")
    Archetypes.load!(base_dir)
    ensure_global_registry()

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:conn_registry, ctx.registry)
      |> Map.put(:lane_manager, ctx.lane)

    local_host = Placement.local_host_name()
    Org.set_host(ctx.db, "k1", local_host)
    Org.set_model(ctx.db, "k1", Model.new("source-claude", effort: "high"), "anthropic")

    stable_identity =
      ctx.db
      |> Org.get("k1")
      |> Map.take([:session_key, :display_name, :owner_user_id, :origin, :archetype])

    put_host_catalog(local_host, "codex", [])

    put_host_catalog_entry(local_host, "codex", %{
      family: "gpt-5.6-sol",
      efforts: ["low", "high"],
      provider: :openai
    })

    put_host_catalog_entry(local_host, "codex", %{
      family: "gpt-explicit",
      efforts: ["high"],
      provider: :openai
    })

    put_host_catalog(local_host, "claude", [])

    put_host_catalog_entry(local_host, "claude", %{
      family: "claude-sonnet-5",
      efforts: [],
      provider: :anthropic
    })

    candidate = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})
    start_lane!(ctx.db, "k1")

    router_opts = [
      db: ctx.db,
      base_dir: base_dir,
      handlers: Gateway.handlers(config),
      session_status: fn session_key -> Gateway.session_status(session_key, ctx.db) end
    ]

    post = fn body ->
      Plug.Test.conn(
        :post,
        "/api/session-control",
        JSON.encode!(Map.put(body, "sessionKey", "k1"))
      )
      |> Plug.Conn.put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Tightbeam.Wire.Router.call(Tightbeam.Wire.Router.init(router_opts))
      |> then(&JSON.decode!(&1.resp_body))
    end

    assert %{
             "ok" => true,
             "status" => %{
               "display" => %{"harness" => "codex"},
               "configuredProjection" => %{
                 "model" => "gpt-5.6-sol",
                 "effort" => "medium"
               }
             }
           } = post.(%{"action" => "set_harness", "harness" => "codex"})

    assert Org.get(ctx.db, "k1").model == Model.new("gpt-5.6-sol", effort: "medium")

    [codex_marker] =
      Projection.list_after(
        ctx.db,
        "k1",
        nil,
        50,
        Org.get(ctx.db, "k1").cleared_through_seq
      )

    assert codex_marker.content =~
             "changed from claude (source-claude (effort high)) to " <>
               "codex (gpt-5.6-sol (effort medium))"

    assert %{
             "ok" => true,
             "status" => %{
               "display" => %{"harness" => "claude"},
               "configuredProjection" => %{
                 "model" => "claude-sonnet-5",
                 "effort" => "medium"
               }
             }
           } = post.(%{"action" => "set_harness", "harness" => "claude"})

    assert Org.get(ctx.db, "k1").model == Model.new("claude-sonnet-5", effort: "medium")

    {:ok, [[before_message_count]]} =
      DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE sessionKey = ?1", ["k1"])

    put_host_catalog(local_host, "codex", [{"other-codex-model", ["low"]}])

    assert %{"ok" => true, "status" => %{"configuredProjection" => %{"model" => "gpt-5.6-sol"}}} =
             post.(%{"action" => "set_harness", "harness" => "codex"})

    assert Org.get(ctx.db, "k1").model == Model.new("gpt-5.6-sol", effort: "medium")

    assert {:ok, [[after_message_count]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE sessionKey = ?1", ["k1"])

    assert after_message_count == before_message_count + 1

    assert %{"ok" => true} = post.(%{"action" => "set_harness", "harness" => "claude"})

    put_host_catalog(local_host, "codex", [])

    put_host_catalog_entry(local_host, "codex", %{
      family: "gpt-5.6-sol",
      efforts: ["low", "high"],
      provider: :openai
    })

    put_host_catalog_entry(local_host, "codex", %{
      family: "gpt-explicit",
      efforts: ["high"],
      provider: :openai
    })

    assert %{
             "ok" => true,
             "status" => %{
               "display" => %{"harness" => "codex"},
               "configuredProjection" => %{
                 "context" => nil,
                 "effort" => "medium",
                 "model" => "gpt-5.6-sol"
               }
             }
           } = post.(%{"action" => "set_harness", "harness" => "codex"})

    assert Org.get(ctx.db, "k1").model == Model.new("gpt-5.6-sol", effort: "medium")

    assert %{"ok" => true} = post.(%{"action" => "set_harness", "harness" => "claude"})

    assert %{
             "ok" => true,
             "status" => %{
               "configuredProjection" => %{
                 "model" => "gpt-explicit",
                 "context" => nil,
                 "effort" => "high"
               }
             }
           } =
             post.(%{
               "action" => "set_harness",
               "harness" => "codex",
               "model" => "gpt-explicit",
               "effort" => "high"
             })

    assert Org.get(ctx.db, "k1").model == Model.new("gpt-explicit", effort: "high")

    assert ctx.db
           |> Org.get("k1")
           |> Map.take([:session_key, :display_name, :owner_user_id, :origin, :archetype]) ==
             stable_identity

    assert %{"ok" => true} =
             post.(%{
               "action" => "set_harness",
               "harness" => "claude",
               "model" => "not-a-claude-model",
               "effort" => "high"
             })

    assert Org.get(ctx.db, "k1").model == Model.new("not-a-claude-model", effort: "high")
  end

  @tag timeout: 180_000
  @tag cold_gateway: true, gateway_harness_switch: true, tmp_dir: true
  test "set_harness changes the engine and projects its home at a turn boundary", ctx do
    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_harness_switch.exs",
      "guarded-gateway-harness-switch: ok"
    )
  end

  @tag timeout: 180_000
  @tag cold_gateway: true, tmp_dir: true
  test "set_harness to Antigravity serves its identity with the handoff and dispatches the next turn",
       ctx do
    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_antigravity_switch.exs",
      "guarded-gateway-antigravity-switch: ok"
    )
  end

  test "a committed harness replacement reports and records an unverified source close", ctx do
    base_dir = role_test_base("harness-unverified-source-close")
    codex_auth = Tightbeam.Homes.home_path(base_dir, "testhost", :codex)
    File.mkdir_p!(codex_auth)
    File.write!(Path.join(codex_auth, "auth.json"), "test-token")
    Archetypes.load!(base_dir)

    start_supervised!(%{
      id: :harness_cleanup_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    config = gateway_config(base_dir, ctx.db, 0)
    local_host = Placement.local_host_name()
    Org.set_host(ctx.db, "k1", local_host)
    Org.append_pointer(ctx.db, "k1", "source-runtime", "created")
    put_host_catalog(local_host, "codex", [])

    put_host_catalog_entry(local_host, "codex", %{
      family: "gpt-5.6-sol",
      efforts: ["medium"],
      provider: :openai
    })

    start_lane!(ctx.db, "k1")
    destination = start_supervised!({AdapterStub, self()})
    source = start_supervised!({CloseErrorAdapterStub, self()})

    selector = fn
      {:codex, "shared", ^local_host} -> {:ok, destination, 1}
      {:claude, "shared", ^local_host} -> {:ok, source, 1}
    end

    start_supervised!({CoordinatorStub, selector})

    assert %{
             ok: true,
             harness: "codex",
             engine_context: "reset",
             conversation_handoff: "session_guidance",
             cleanup_status: "unverified",
             warning: "runtime close could not be verified",
             lifecycle_event_id: event_id
           } =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               principal: {:user, "carla"},
               session_key: "k1",
               params: %{
                 setting: "set_harness",
                 harness: "codex",
                 model: "gpt-5.6-sol",
                 effort: "medium"
               }
             })

    assert is_integer(event_id)
    assert_receive {:close_session_failed, "source-runtime"}

    assert Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "runtime_cleanup_unverified" and
               event.subject == "source-runtime" and
               JSON.decode!(event.detail)["principal"] == inspect({:user, "carla"})
           end)
  end

  test "set_harness durably accepts without writing the new home while a turn runs", ctx do
    base_dir = role_test_base("harness-running-turn")
    codex_auth = Tightbeam.Homes.home_path(base_dir, "testhost", :codex)
    File.mkdir_p!(codex_auth)
    File.write!(Path.join(codex_auth, "auth.json"), "test-token")
    Archetypes.load!(base_dir)

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:conn_registry, ctx.registry)
      |> Map.put(:lane_manager, ctx.lane)

    local_host = Placement.local_host_name()
    Org.set_host(ctx.db, "k1", local_host)
    put_host_catalog(local_host, "codex", [])

    put_host_catalog_entry(local_host, "codex", %{
      family: "gpt-5.6-sol",
      efforts: ["medium"],
      provider: :openai
    })

    assert {:ok, _seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: "k1",
               message_id: "set-harness-running",
               origin: "user:carla",
               prompt: "hold the harness boundary"
             })

    parent = self()

    start_lane!(ctx.db, "k1", fn _turn ->
      send(parent, {:set_harness_turn_started, self()})

      receive do
        :finish_set_harness_turn -> {:ok, %{}}
      end
    end)

    assert_receive {:set_harness_turn_started, runner}
    before = Org.get(ctx.db, "k1")
    assert before.mechanical_status == "running"
    home = Tightbeam.Homes.home_path(base_dir, local_host, :codex)
    assert File.read!(Path.join(home, "auth.json")) == "test-token"
    refute File.exists?(Path.join([home, ".tightbeam", "manifest"]))

    assert %{ok: true, accepted: true, applies: "after_turn", change_id: change_id} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{
                 setting: "set_harness",
                 harness: "codex",
                 model: "gpt-5.6-sol",
                 effort: "medium"
               }
             })

    assert [{^change_id, %{"harness" => "codex"}}] =
             Tightbeam.RuntimeChanges.pending(ctx.db, "k1")

    assert Org.get(ctx.db, "k1") == before
    assert File.read!(Path.join(home, "auth.json")) == "test-token"
    refute File.exists?(Path.join([home, ".tightbeam", "manifest"]))
    send(runner, :finish_set_harness_turn)
  end

  test "set_harness defers over a durable running turn after its lane becomes idle", ctx do
    candidate = start_supervised!({FailingCandidateAdapterStub, self()})

    {config, _local_host} =
      queued_harness_switch_config!(ctx, "harness-orphaned-running-turn", candidate)

    Org.append_pointer(ctx.db, "k1", "source-session", "created")

    {:ok, running_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "orphaned-running-turn",
        origin: "user:carla",
        prompt: "still executing after lane restart"
      })

    {:ok, queued_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "orphaned-running-turn-followup",
        origin: "user:carla",
        prompt: "keep this queued"
      })

    assert {:ok, claimed_turn} = Ledger.claim_next(ctx.db, "k1", "interrupted-lane")
    assert claimed_turn.seq == running_seq

    before = Org.get(ctx.db, "k1")
    before_pointer = Org.current_pointer(ctx.db, "k1")
    assert Ledger.running?(ctx.db, "k1")
    assert Ledger.pending_count(ctx.db, "k1") == 2

    assert %{ok: true, accepted: true, applies: "after_turn", change_id: change_id} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_harness", harness: "codex", model: "gpt-5.6-sol"}
             })

    assert [{^change_id, %{"harness" => "codex"}}] =
             Tightbeam.RuntimeChanges.pending(ctx.db, "k1")

    refute_received :candidate_prepare_attempted
    assert Org.get(ctx.db, "k1") == before
    assert Org.current_pointer(ctx.db, "k1") == before_pointer
    assert Ledger.running?(ctx.db, "k1")
    assert Ledger.pending_count(ctx.db, "k1") == 2

    assert {:ok, queued_rows} =
             DB.query(
               ctx.db,
               "SELECT seq,status,messageId FROM turns WHERE sessionKey='k1' ORDER BY seq"
             )

    assert queued_rows == [
             [running_seq, "running", "orphaned-running-turn"],
             [queued_seq, "queued", "orphaned-running-turn-followup"]
           ]

    refute Enum.any?(Projection.list_after(ctx.db, "k1", nil, 100), fn message ->
             message.marker && message.marker.kind == "harness-switch"
           end)
  end

  test "accepted handoff applies after the real terminal and retains its result", ctx do
    ensure_global_registry()
    parent = self()
    origin = "user:" <> Org.get(ctx.db, "k1").owner_user_id
    candidate = start_supervised!({CandidateAdapterStub, parent})
    {config, _host} = queued_harness_switch_config!(ctx, "deferred-handoff", candidate)
    stop_supervised!({:lane, "k1"})
    {seq, _message} = enqueue_gateway_prompt!(ctx.db, "k1", origin, "finish once")

    start_lane!(
      ctx.db,
      "k1",
      fn _turn ->
        send(parent, {:deferred_runner, self()})

        receive do
          :finish ->
            {:appended, result} =
              Projection.append(ctx.db, %{
                session_key: "k1",
                role: "assistant",
                sender: "agent:author",
                content: "finished once"
              })

            send(parent, {:kept_result, result.id})
            {:ok, %{}}
        end
      end,
      before_turn: fn key ->
        :ok = Gateway.apply_pending_runtime_changes(config, ctx.db, key)
        send(parent, :changes_processed)
        :ok
      end
    )

    assert_receive {:deferred_runner, worker}
    assert_receive :changes_processed

    assert %{accepted: true, applies: "after_turn", change_id: id} =
             Gateway.handlers(config)["tune"].(%{
               origin: origin,
               session_key: "k1",
               params: %{
                 setting: "set_harness",
                 harness: "codex",
                 model: "gpt-5.6-sol",
                 effort: "medium"
               }
             })

    assert %{accepted: true, change_id: second_id} =
             Gateway.handlers(config)["tune"].(%{
               origin: origin,
               session_key: "k1",
               params: %{
                 setting: "set_harness",
                 harness: "codex",
                 model: "gpt-5.6-sol",
                 effort: "medium"
               }
             })

    refute_received {:candidate_created, _, _}
    assert Org.get(ctx.db, "k1").harness == "claude"
    send(worker, :finish)
    assert_receive {:kept_result, result_id}
    assert_receive {:candidate_created, "candidate-1", _}, 5_000
    assert_receive {:candidate_created, "candidate-2", _}, 5_000
    assert_receive :changes_processed, 5_000
    assert Org.get(ctx.db, "k1").harness == "codex"
    assert Org.current_pointer(ctx.db, "k1").harness_session_id == "candidate-2"

    assert {:ok, [["applied"]]} =
             DB.query(ctx.db, "SELECT state FROM runtime_changes WHERE id=?1", [id])

    assert {:ok, [["applied"]]} =
             DB.query(ctx.db, "SELECT state FROM runtime_changes WHERE id=?1", [second_id])

    assert {:ok, [["delivered"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    assert {:ok, [["finished once"]]} =
             DB.query(ctx.db, "SELECT content FROM messages WHERE id=?1", [result_id])

    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT count(*) FROM turns WHERE sessionKey='k1'")
    refute_received {:deferred_runner, _}
  end

  test "accepted handoff failure is readable after terminal and does not replay", ctx do
    parent = self()
    origin = "user:" <> Org.get(ctx.db, "k1").owner_user_id
    candidate = start_supervised!({FailingCandidateAdapterStub, parent})
    {config, _host} = queued_harness_switch_config!(ctx, "deferred-failure", candidate)
    Org.append_pointer(ctx.db, "k1", "source-session", "created")
    stop_supervised!({:lane, "k1"})
    {seq, _message} = enqueue_gateway_prompt!(ctx.db, "k1", origin, "complete before failure")

    start_lane!(
      ctx.db,
      "k1",
      fn _ ->
        send(parent, {:failure_runner, self()})

        receive do
          :finish -> {:ok, %{}}
        end
      end,
      before_turn: fn key ->
        :ok = Gateway.apply_pending_runtime_changes(config, ctx.db, key)
        send(parent, :failure_changes_processed)
        :ok
      end
    )

    assert_receive {:failure_runner, worker}
    assert_receive :failure_changes_processed

    assert %{ok: true, accepted: true, change_id: id, applies: "after_turn"} =
             Gateway.handlers(config)["tune"].(%{
               origin: origin,
               session_key: "k1",
               params: %{
                 setting: "set_harness",
                 harness: "codex",
                 model: "gpt-5.6-sol",
                 effort: "medium"
               }
             })

    assert %{runtimeChanges: [%{changeId: ^id, state: "pending", result: nil}]} =
             Gateway.session_status("k1", ctx.db)

    refute_received :candidate_prepare_attempted
    send(worker, :finish)
    assert_receive :candidate_prepare_attempted, 5_000
    assert_receive :failure_changes_processed, 5_000

    assert %{
             runtimeChanges: [
               %{
                 changeId: ^id,
                 state: "failed",
                 result: %{"ok" => false, "code" => "model_apply_failed"}
               }
             ]
           } =
             Gateway.session_status("k1", ctx.db)

    assert Org.get(ctx.db, "k1").harness == "claude"
    assert Org.current_pointer(ctx.db, "k1").harness_session_id == "source-session"

    assert {:ok, [["delivered"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT count(*) FROM turns WHERE sessionKey='k1'")
    assert Tightbeam.RuntimeChanges.pending(ctx.db, "k1") == []
  end

  test "queued set_harness handoff preserves plain notices and excludes sender-retracted sources",
       ctx do
    ensure_global_registry()
    candidate = start_supervised!({BlockingCandidateAdapterStub, self()})
    {config, _local_host} = queued_harness_switch_config!(ctx, "queued-handoff", candidate)

    {:appended, history_user} =
      Projection.append(ctx.db, %{
        session_key: "k1",
        role: "user",
        sender: "user:carla",
        content: "prior durable user context"
      })

    {:appended, history_agent} =
      Projection.append(ctx.db, %{
        session_key: "k1",
        role: "assistant",
        sender: "agent:reviewer",
        content: "prior durable agent context"
      })

    assert history_user.seq < history_agent.seq

    :ok =
      DB.execute(ctx.db, """
      INSERT INTO assignments
        (id,subject,holderKey,openedByUser,openedAt,state)
      VALUES ('asg_handoff','handoff','k1','carla',1,'open')
      """)

    :ok =
      DB.execute(ctx.db, """
      INSERT INTO assignment_effects (assignmentId,effectKind)
      VALUES ('asg_handoff','coordination')
      """)

    {other_suppressed_seq, other_suppressed_message} =
      enqueue_gateway_prompt!(
        ctx.db,
        "k1",
        "user:carla",
        "other suppression reason durable context"
      )

    assert {:ok, true} =
             DB.transaction(ctx.db, fn txn ->
               Ledger.cancel_queued_in_txn(
                 txn,
                 other_suppressed_seq,
                 "queued-message-suppressed: another_reason"
               )
             end)

    {replacement_source_seq, replacement_source_message} =
      enqueue_gateway_prompt!(
        ctx.db,
        "k1",
        "session:sender",
        "exact sender replacement source to omit"
      )

    assert {:ok, true} =
             DB.transaction(ctx.db, fn txn ->
               Ledger.cancel_queued_in_txn(
                 txn,
                 replacement_source_seq,
                 "sender_requested_replacement"
               )
             end)

    :ok =
      EventLog.lifecycle(
        ctx.db,
        "queued_message_suppressed",
        Integer.to_string(replacement_source_seq),
        JSON.encode!(%{
          messageKind: "sender-replacement",
          cause: "sender_requested_replacement"
        })
      )

    assert {:ok, [["canceled", "queued-message-suppressed: sender_requested_replacement"]]} =
             DB.query(
               ctx.db,
               "SELECT status,error FROM turns WHERE seq=?1",
               [replacement_source_seq]
             )

    {unattributed_canceled_seq, unattributed_canceled_message} =
      enqueue_gateway_prompt!(
        ctx.db,
        "k1",
        "user:carla",
        "unattributed canceled durable context"
      )

    assert {:ok, true} =
             DB.transaction(ctx.db, fn txn ->
               Ledger.cancel_queued_in_txn(
                 txn,
                 unattributed_canceled_seq,
                 "unrelated cancellation"
               )
             end)

    wake =
      Wakes.schedule(ctx.db, %{
        session_key: "k1",
        origin: "process:tightbeam",
        prompt: "pending plain notice",
        due_at: System.system_time(:millisecond),
        assignment_id: "asg_handoff"
      })

    assert [carrier_id] =
             Tightbeam.NoticeBatcher.recover(ctx.db, System.system_time(:millisecond),
               conn_registry: ctx.registry,
               lane_manager: ctx.lane
             )

    assert %{delivered_turn_seq: notice_seq} = Wakes.get(ctx.db, wake.wake_id)

    assert {:ok, [[^notice_seq, notice_message_id]]} =
             DB.query(ctx.db, "SELECT seq,messageId FROM turns WHERE wakeId=?1", [carrier_id])

    notice_message = Projection.get(ctx.db, notice_message_id)
    assert notice_message.seq != notice_seq

    {first_seq, first_message} =
      enqueue_gateway_prompt!(ctx.db, "k1", "user:carla", "first queued request")

    {second_seq, second_message} =
      enqueue_gateway_prompt!(ctx.db, "k1", "agent:reviewer", "second queued request")

    tune = Gateway.handlers(config)["tune"]

    task =
      Task.async(fn ->
        tune.(%{
          origin: "user:carla",
          session_key: "k1",
          params: %{setting: "set_harness", harness: "codex", model: "gpt-5.6-sol"}
        })
      end)

    assert_receive {:candidate_handoff_ready, guidance}, 60_000
    assert guidance =~ "Cross-harness handoff from durable session records"
    assert guidance =~ ~s("sender":"user:carla")
    assert guidance =~ ~s("sender":"agent:reviewer")
    refute guidance =~ "pending plain notice"
    refute guidance =~ "exact sender replacement source to omit"
    assert guidance =~ "other suppression reason durable context"
    assert guidance =~ "unattributed canceled durable context"

    assert {prior_user_index, _} = :binary.match(guidance, "prior durable user context")
    assert {prior_agent_index, _} = :binary.match(guidance, "prior durable agent context")

    assert {unattributed_index, _} =
             :binary.match(guidance, "unattributed canceled durable context")

    assert prior_user_index < prior_agent_index
    assert prior_agent_index < unattributed_index

    refute guidance =~ "first queued request"
    refute guidance =~ "second queued request"
    refute guidance =~ "late queued request"

    {late_seq, late_message} =
      enqueue_gateway_prompt!(ctx.db, "k1", "user:carla", "late queued request")

    send(candidate, :allow_candidate)

    assert %{ok: true, harness: "codex", engine_context: "reset"} = Task.await(task, 60_000)
    assert Org.get(ctx.db, "k1").cleared_through_seq == unattributed_canceled_message.seq
    assert Ledger.pending_count(ctx.db, "k1") == 4

    assert {:ok, queued_rows} =
             DB.query(
               ctx.db,
               "SELECT seq,status,messageId FROM turns WHERE sessionKey='k1' ORDER BY seq"
             )

    assert queued_rows == [
             [other_suppressed_seq, "canceled", other_suppressed_message.id],
             [replacement_source_seq, "canceled", replacement_source_message.id],
             [unattributed_canceled_seq, "canceled", unattributed_canceled_message.id],
             [notice_seq, "queued", notice_message.id],
             [first_seq, "queued", first_message.id],
             [second_seq, "queued", second_message.id],
             [late_seq, "queued", late_message.id]
           ]

    assert {:ok, [["queued"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [notice_seq])

    visible_after_switch = Projection.list_after(ctx.db, "k1", nil, 100, history_agent.seq)

    assert Enum.any?(visible_after_switch, &(&1.id == notice_message.id))
    assert Enum.any?(visible_after_switch, &(&1.id == first_message.id))
    assert Enum.any?(visible_after_switch, &(&1.id == second_message.id))
    assert Enum.any?(visible_after_switch, &(&1.id == late_message.id))
    assert Enum.any?(visible_after_switch, &(&1.marker && &1.marker.kind == "harness-switch"))

    for expected_seq <- [notice_seq, first_seq, second_seq, late_seq] do
      assert {:ok, turn} = Ledger.claim_next(ctx.db, "k1", "test")
      assert turn.seq == expected_seq
      if expected_seq == notice_seq, do: assert(turn.prompt =~ "pending plain notice")

      assert :ok =
               Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    end

    assert :none = Ledger.claim_next(ctx.db, "k1", "test")
  end

  test "queued set_harness candidate failure leaves source, history, and queue intact", ctx do
    candidate = start_supervised!({FailingCandidateAdapterStub, self()})

    {config, _local_host} =
      queued_harness_switch_config!(ctx, "queued-handoff-failure", candidate)

    Org.append_pointer(ctx.db, "k1", "source-session", "created")

    {first_seq, first_message} =
      enqueue_gateway_prompt!(ctx.db, "k1", "user:carla", "first remains queued")

    {second_seq, second_message} =
      enqueue_gateway_prompt!(ctx.db, "k1", "user:carla", "second remains queued")

    before = Org.get(ctx.db, "k1")
    before_pointer = Org.current_pointer(ctx.db, "k1")

    assert %{ok: false, code: "model_apply_failed", message: message} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_harness", harness: "codex", model: "gpt-5.6-sol"}
             })

    assert message =~ ":deliberate_candidate_failure"

    assert Org.get(ctx.db, "k1").harness == before.harness
    assert Org.get(ctx.db, "k1").cleared_through_seq == before.cleared_through_seq
    assert Org.current_pointer(ctx.db, "k1") == before_pointer
    assert Ledger.pending_count(ctx.db, "k1") == 2

    assert {:ok, queued_rows} =
             DB.query(
               ctx.db,
               "SELECT seq,status,messageId FROM turns WHERE sessionKey='k1' ORDER BY seq"
             )

    assert queued_rows == [
             [first_seq, "queued", first_message.id],
             [second_seq, "queued", second_message.id]
           ]

    refute Enum.any?(Projection.list_after(ctx.db, "k1", nil, 100), fn message ->
             message.marker && message.marker.kind == "harness-switch"
           end)
  end

  # A picker ref is passed through to the destination harness without filling
  # an effort tier from the discovery catalog.
  test "set_harness passes through the bare model id advertised by its destination catalog",
       ctx do
    base_dir = role_test_base("harness-bare-model")
    codex_auth = Tightbeam.Homes.home_path(base_dir, "testhost", :codex)
    File.mkdir_p!(codex_auth)
    File.write!(Path.join(codex_auth, "auth.json"), "test-token")
    Archetypes.load!(base_dir)
    session = Org.get(ctx.db, "k1")
    provider_model = "provider-offered-model-x91"

    put_host_catalog(session.host, "codex", [])

    put_host_catalog_entry(session.host, "codex", %{
      family: provider_model,
      name: provider_model,
      display_name: provider_model,
      efforts: ["medium"],
      provider: :openai
    })

    candidate = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:conn_registry, ctx.registry)
      |> Map.put(:lane_manager, ctx.lane)

    start_supervised!(%{
      id: :harness_bare_model_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    start_lane!(ctx.db, "k1")

    assert %{ok: true, harness: "codex"} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{setting: "set_harness", harness: "codex", model: provider_model}
             })

    assert Org.get(ctx.db, "k1").model == Model.new(provider_model)

    # And the value under test is one the picker really does advertise for this
    # session, so the case cannot keep passing if the advertised shape drifts. Read
    # after the swap, because that is when the picker is offering codex's models.
    advertised =
      Gateway.session_status("k1", ctx.db).capabilities.setModel.options
      |> Enum.map(& &1.value)

    assert provider_model in advertised
    refute Enum.any?(advertised, &String.contains?(&1, "["))
  end

  test "set_harness keeps an overridden identity name and projects the new harness home", ctx do
    base_dir = role_test_base("harness-override")
    codex_auth = Tightbeam.Homes.home_path(base_dir, "testhost", :codex)
    File.mkdir_p!(codex_auth)
    File.write!(Path.join(codex_auth, "auth.json"), "test-token")
    put_skill!(base_dir, "review", "# Review")
    base = Archetypes.load!(base_dir)["default"]
    candidate = start_supervised!({CandidateAdapterStub, self()})
    start_supervised!({CoordinatorStub, candidate})

    {:ok, overrides} =
      Archetypes.normalize_overrides(base_dir, base, %{"skills_add" => ["review"]})

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:conn_registry, ctx.registry)
      |> Map.put(:lane_manager, ctx.lane)

    start_supervised!(%{
      id: :harness_override_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    identity_name = Placement.identity_name(config, base, overrides, :claude)
    assert Placement.identity_name(config, base, overrides, :codex) == identity_name
    Org.set_identity(ctx.db, "k1", overrides, identity_name)
    start_lane!(ctx.db, "k1")

    assert %{ok: true, harness: "codex"} =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{
                 setting: "set_harness",
                 harness: "codex",
                 model: "gpt-5.6-sol",
                 effort: "medium"
               }
             })

    assert Org.get(ctx.db, "k1").identity_name == identity_name
    home = Tightbeam.Homes.home_path(base_dir, "testhost", :codex)
    assert_receive {:candidate_guidance, "candidate-1", guidance}
    assert guidance =~ "Codex developer message"

    assert guidance =~
             "tightbeam transcript --session \"k1\" --limit 50 --no-notices --format text"

    refute File.exists?(Path.join(home, "AGENTS.md"))

    assert JSON.decode!(File.read!(Path.join([home, ".tightbeam", "manifest"])))["harness"] ==
             "codex"
  end

  test "deliver_prompt commits echo+turn once and client duplicate short-circuits", ctx do
    opts = [
      db: ctx.db,
      conn_registry: ctx.registry,
      lane_manager: ctx.lane,
      device_id: "d1",
      client_message_id: "c_1"
    ]

    assert Gateway.deliver_prompt("k1", "user:carla", "hello", opts) == :appended
    assert_receive {:push_message, "k1", _seq, %{"type" => "message", "role" => "user"}}

    assert_receive {:push,
                    %{"event" => "prompt_turn_state", "payload" => %{"state" => "accepted"}}}

    assert_receive {:ensure_lane, "k1"}
    assert Gateway.deliver_prompt("k1", "user:carla", "hello", opts) == :duplicate
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM messages")
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")
  end

  test "the scheduler delivers a wake before the manager registers without a bounce", ctx do
    assert_startup_delivery(ctx, :unregistered)
  end

  test "the scheduler delivers a wake during manager initialization without a bounce", ctx do
    assert_startup_delivery(ctx, :initializing)
  end

  defp assert_startup_delivery(ctx, phase) do
    stop_supervised!(LaneDoorbell)
    manager = Tightbeam.LaneManager
    sender = "startup-wake-sender"
    create_session(ctx.db, sender, ctx.device.user_id)
    assert Process.whereis(manager) == nil

    delivery_opts = [conn_registry: ctx.registry, lane_manager: manager]

    Tightbeam.Wakes.schedule(ctx.db, %{
      session_key: "k1",
      creator_session_key: sender,
      origin: "session:" <> sender,
      prompt: "run after the manager starts",
      due_at: System.system_time(:millisecond)
    })

    lane_sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    parent = self()

    manager_spec =
      {Tightbeam.LaneManager,
       db: ctx.db,
       name: manager,
       lane_sup: lane_sup,
       task_sup: Tightbeam.TurnTaskSupervisor,
       runner: fn _turn -> {:ok, %{text: "delivered"}} end,
       on_terminal: fn key, turn_seq -> send(parent, {:startup_terminal, key, turn_seq}) end}

    initializing =
      if phase == :initializing, do: hold_delivery_manager_init(ctx.db, manager, manager_spec)

    scheduler =
      start_supervised!(
        {Tightbeam.Wakes,
         db: ctx.db,
         name: Tightbeam.WakeScheduler,
         delivery_opts: delivery_opts,
         deliver: fn wake ->
           Gateway.deliver_prompt(
             wake.session_key,
             wake.origin,
             wake.prompt,
             [db: ctx.db, wake_id: wake.wake_id, sender: wake.origin] ++ delivery_opts
           )
         end}
      )

    assert :ok = Tightbeam.Wakes.fire_due(scheduler, 15_000)

    assert {:ok, [[seq, "queued"]]} =
             DB.query(ctx.db, "SELECT seq, status FROM turns WHERE sessionKey='k1'")

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "SELECT prompt FROM wakes WHERE sessionKey=?1 AND wakeId LIKE 'w_unresponsive_%'",
               [sender]
             )

    case initializing do
      nil ->
        start_supervised!(manager_spec)

      {pid, task} ->
        :erlang.resume_process(pid)
        assert {:ok, ^pid} = Task.await(task, 15_000)
    end

    assert_receive {:startup_terminal, "k1", ^seq}, 15_000
    assert Process.whereis(Tightbeam.WakeScheduler) == scheduler

    manager_pid = Process.whereis(manager)
    refute Map.has_key?(:sys.get_state(manager_pid, 15_000).lanes, manager_pid)

    assert {:ok, [[^seq, "delivered"]]} =
             DB.query(ctx.db, "SELECT seq, status FROM turns WHERE sessionKey='k1'")
  end

  defp hold_delivery_manager_init(db, manager, child) do
    parent = self()
    gate = make_ref()

    debug = fn
      false, {:in, {:"$gen_call", {caller, _tag}, _request}}, _name ->
        if caller == Process.whereis(manager) do
          send(parent, {gate, caller})

          receive do
            ^gate -> true
          after
            15_000 -> true
          end
        else
          false
        end

      state, _event, _name ->
        state
    end

    :ok = :sys.install(db, {gate, debug, false}, 15_000)

    supervisor =
      start_supervised!(
        Supervisor.child_spec({DynamicSupervisor, strategy: :one_for_one},
          id: :startup_delivery_manager_supervisor
        )
      )

    task = Task.async(fn -> DynamicSupervisor.start_child(supervisor, child) end)
    assert_receive {^gate, pid}, 15_000
    assert :erlang.suspend_process(pid)
    send(Process.whereis(db), gate)
    :ok = :sys.remove(db, gate, 15_000)
    {pid, task}
  end

  test "a running manager that cannot start the recipient lane still bounces", ctx do
    assert_lane_down_delivery(ctx, :unavailable_lane)
  end

  test "an initialized manager that times out still warns and bounces", ctx do
    assert_lane_down_delivery(ctx, :manager_timeout)
  end

  defp assert_lane_down_delivery(ctx, failure) do
    sender = "unavailable-lane-sender"
    create_session(ctx.db, sender, ctx.device.user_id)
    origin = "session:" <> sender

    manager =
      start_supervised!(
        {Tightbeam.LaneManager,
         db: ctx.db,
         name: :unavailable_lane_manager,
         lane_sup: :unavailable_delivery_lane_supervisor,
         task_sup: Tightbeam.TurnTaskSupervisor,
         runner: fn _turn -> flunk("an unavailable lane cannot run a turn") end}
      )

    if failure == :manager_timeout do
      :ok = :logger.add_handler(:gateway_lane_warning, LaneWarning, %{config: %{test: self()}})
      on_exit(fn -> :logger.remove_handler(:gateway_lane_warning) end)
      :ok = :sys.suspend(manager, 15_000)
    end

    try do
      assert :appended =
               Gateway.deliver_prompt("k1", origin, "keep queued",
                 db: ctx.db,
                 conn_registry: ctx.registry,
                 lane_manager: manager,
                 sender: origin
               )
    after
      if failure == :manager_timeout, do: :sys.resume(manager, 15_000)
    end

    if failure == :manager_timeout do
      reason = {:timeout, {GenServer, :call, [manager, {:ensure_lane, "k1"}, 5_000]}}

      warning =
        "lane nudge after a committed delivery to k1 did not complete; " <>
          "the lane manager's next reconcile starts it: #{inspect(reason)}"

      assert_receive {:lane_warning, ^warning}, 15_000
    end

    assert {:ok, [[message_id, "queued"]]} =
             DB.query(ctx.db, "SELECT messageId, status FROM turns WHERE sessionKey='k1'")

    expected =
      "Message #{message_id} to k1 has not been read yet because the recipient's lane is down. " <>
        "The original message remains queued."

    assert {:ok, [[^expected]]} =
             DB.query(
               ctx.db,
               "SELECT prompt FROM wakes WHERE sessionKey=?1 AND wakeId LIKE 'w_unresponsive_%'",
               [sender]
             )
  end

  test "REST human post and attachment assessment allow an ordinary user in another owner's session",
       ctx do
    Devices.add_user(ctx.db, "guest-user", false)
    Devices.set_user_admin(ctx.db, "guest-user", false)
    submitter = %{"identity" => "guest-user", "displayName" => "Guest"}

    body = %{
      verb: "post",
      asUser: "guest-user",
      sessionKey: "k1",
      params: %{
        clientMessageId: "c_guest_rest",
        deviceId: "chat_guest",
        content: "guest message",
        submitter: submitter
      }
    }

    response = rest_post(ctx, "tbc_test", body)
    assert response.status == 200, response.resp_body
    message_id = JSON.decode!(response.resp_body)["result"]["messageId"]

    assert %{sender: "user:guest-user", submitter: ^submitter} =
             Projection.get(ctx.db, message_id)

    assert {:ok, [["user:guest-user", "[from Guest]\n\nguest message"]]} =
             DB.query(ctx.db, "SELECT origin,prompt FROM turns WHERE messageId=?1", [message_id])

    assessment =
      rest_post(ctx, "tbc_test", %{
        verb: "assess_attachments",
        asUser: "guest-user",
        sessionKey: "k1",
        params: %{clientMessageId: "c_guest_assess", assetIds: []}
      })

    assert assessment.status == 200, assessment.resp_body

    assert %{"result" => %{"sessionKey" => "k1", "attachments" => []}} =
             JSON.decode!(assessment.resp_body)
  end

  test "human posts without a submitter name a non-owner and preserve the owner's label", ctx do
    Devices.add_user(ctx.db, "guest-user", false)
    Devices.set_user_admin(ctx.db, "guest-user", false)

    owner_session = Org.get(ctx.db, "k1")

    Org.create(ctx.db, %{
      owner_session
      | session_key: "owner-identity",
        display_name: "Owner identity"
    })

    for {user, label, client_id, session_key} <- [
          {"guest-user", "guest-user", "c_guest_without_submitter", "k1"},
          {ctx.device.user_id, "You", "c_owner_without_submitter", "owner-identity"}
        ] do
      body = %{
        verb: "post",
        asUser: user,
        sessionKey: session_key,
        params: %{clientMessageId: client_id, deviceId: "chat_identity", content: "hello"}
      }

      response = rest_post(ctx, "tbc_test", body)
      assert response.status == 200, response.resp_body
      message_id = JSON.decode!(response.resp_body)["result"]["messageId"]
      assert Projection.get(ctx.db, message_id).sender == "user:#{user}"

      assert {:ok, [[prompt]]} =
               DB.query(ctx.db, "SELECT prompt FROM turns WHERE messageId=?1", [message_id])

      assert prompt == "[from #{label}]\n\nhello"

      retry = rest_post(ctx, "tbc_test", body)
      assert retry.status == 200
      assert JSON.decode!(retry.resp_body)["result"]["messageId"] == message_id
    end
  end

  test "REST human post records an attributed message and turn and returns the same IDs on retry",
       ctx do
    # Main #751 validates attachment assets and its own tests cover them; this
    # 0.1.16 receipt test posts text.
    body = %{
      verb: "post",
      asUser: "carla",
      sessionKey: "k1",
      params: %{
        clientMessageId: "c_rest_1",
        deviceId: "chat_test",
        content: "hello"
      }
    }

    first = rest_post(ctx, "tbc_test", body)
    assert first.status == 200

    assert %{
             "result" => %{
               "outcome" => "recorded",
               "sessionKey" => "k1",
               "deviceId" => "chat_test",
               "clientMessageId" => "c_rest_1",
               "messageId" => message_id,
               "turnSeq" => turn_seq
             }
           } = JSON.decode!(first.resp_body)

    message = Projection.get(ctx.db, message_id)
    assert message.content == "hello"
    assert message.sender == "user:carla"
    assert message.attachments == []

    assert {:ok, [[^turn_seq, ^message_id]]} =
             DB.query(ctx.db, "SELECT seq,messageId FROM turns WHERE seq=?1", [turn_seq])

    assert_receive {:ensure_lane, "k1"}
    duplicate = rest_post(ctx, "tbc_test", body)
    assert duplicate.status == 200

    assert %{
             "result" => %{
               "outcome" => "duplicate",
               "messageId" => ^message_id,
               "turnSeq" => ^turn_seq
             }
           } = JSON.decode!(duplicate.resp_body)

    # Main #751 maps a reused client message id to HTTP 409.
    conflict = rest_post(ctx, "tbc_test", put_in(body, [:params, :content], "different"))
    assert conflict.status == 409
    assert %{"error" => %{"code" => "client_message_conflict"}} = JSON.decode!(conflict.resp_body)
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM messages")
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")
  end

  test "REST human post rejects device sign-in, missing user, bad target and invalid content",
       ctx do
    body = %{
      verb: "post",
      asUser: "carla",
      sessionKey: "k1",
      params: %{clientMessageId: "c_rest_2", deviceId: "chat_test", content: "hello"}
    }

    # Main #775: only the org credential may REST-post as a user.
    device = rest_post(ctx, ctx.device.token, body)
    assert device.status == 400
    assert %{"error" => %{"message" => "verb not allowed: post"}} = JSON.decode!(device.resp_body)

    no_user = rest_post(ctx, "tbc_test", Map.delete(body, :asUser))
    assert no_user.status == 403
    assert %{"error" => %{"code" => "principal_required"}} = JSON.decode!(no_user.resp_body)

    assert rest_post(ctx, "tbc_test", Map.put(body, :role, "other")).status == 400
    assert rest_post(ctx, "tbc_test", Map.put(body, :sessionKey, "missing")).status == 404

    assert rest_post(ctx, "tbc_test", put_in(body, [:params, :clientMessageId], "bad")).status ==
             400

    invalid = rest_post(ctx, "tbc_test", put_in(body, [:params, :content], 123))
    assert invalid.status == 400
    assert %{"error" => %{"code" => "invalid_message"}} = JSON.decode!(invalid.resp_body)

    :ok = DB.execute(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey='k1'")
    retired = rest_post(ctx, "tbc_test", body)
    assert retired.status == 400
    assert %{"error" => %{"code" => "not_deliverable"}} = JSON.decode!(retired.resp_body)
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM messages")
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")
  end

  test "REST human post preserves large decoded prompts and stable retry receipts", ctx do
    for {content, index} <-
          Enum.with_index([
            String.duplicate("x", 65_535),
            String.duplicate("x", 65_536),
            String.duplicate("x", 65_537),
            String.duplicate("é", 40_000),
            String.duplicate("\"\n\u0001", 30_000),
            String.duplicate("x", 3_000_000)
          ]) do
      body = %{
        verb: "post",
        asUser: "carla",
        sessionKey: "k1",
        params: %{clientMessageId: "c_large_#{index}", deviceId: "chat_test", content: content}
      }

      response = rest_post(ctx, "tbc_test", body)
      assert response.status == 200
      receipt = JSON.decode!(response.resp_body)["result"]
      assert receipt["outcome"] == "recorded"
      assert Projection.get(ctx.db, receipt["messageId"]).content == content
      duplicate = rest_post(ctx, "tbc_test", body)
      assert duplicate.status == 200

      assert JSON.decode!(duplicate.resp_body)["result"] ==
               receipt
               |> Map.delete("ack")
               |> Map.merge(%{"outcome" => "duplicate", "dedupe" => "duplicate"})
    end

    assert {:ok, [[6]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM messages")
  end

  test "REST human post refuses session tokens and requires org user attribution", ctx do
    token = Org.get(ctx.db, "k1").cli_token

    body = %{
      verb: "post",
      asUser: "carla",
      sessionKey: "k1",
      params: %{clientMessageId: "c_session_1", deviceId: "chat_test", content: "hello"}
    }

    rejected = rest_post(ctx, token, body)
    assert rejected.status == 400

    assert %{"error" => %{"code" => "invalid_message", "message" => "verb not allowed: post"}} =
             JSON.decode!(rejected.resp_body)

    as_role = body |> Map.delete(:asUser) |> Map.put(:as, "coder")
    refused = rest_post(ctx, "tbc_test", as_role)
    assert refused.status == 403
    assert %{"error" => %{"code" => "principal_required"}} = JSON.decode!(refused.resp_body)
  end

  test "REST post stages behind a running turn and keeps its identity receipt", ctx do
    Roles.create!(ctx.db, "rest-recipient", "carla", "k1")

    {:appended, current_message} =
      Tightbeam.Projection.append(ctx.db, %{
        session_key: "k1",
        role: "user",
        content: "current running work",
        sender: "session:k1"
      })

    {:ok, current_seq} =
      Tightbeam.Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: current_message.id,
        origin: "session:k1",
        prompt: "current running work"
      })

    assert {:ok, %{seq: ^current_seq, owner_lease: lease}} =
             Tightbeam.Ledger.claim_next(ctx.db, "k1", "rest-post-test")

    Wakes.schedule(ctx.db, %{
      session_key: "k1",
      target_role: "rest-recipient",
      origin: "user:carla",
      prompt: "earlier source",
      due_at: 0,
      class: "blocker"
    })

    body = %{
      verb: "post",
      asUser: "carla",
      sessionKey: "k1",
      params: %{clientMessageId: "c_now", deviceId: "chat_test", content: "now"}
    }

    response = rest_post(ctx, "tbc_test", body)
    assert response.status == 200

    assert %{
             "result" => %{
               "outcome" => "recorded",
               "sessionKey" => "k1",
               "deviceId" => "chat_test",
               "clientMessageId" => "c_now",
               "messageId" => message_id,
               "turnSeq" => nil
             }
           } = JSON.decode!(response.resp_body)

    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")

    assert {:ok, [[^message_id, "user", "chat_test", "c_now"]]} =
             DB.query(
               ctx.db,
               "SELECT id,role,deviceId,clientMessageId FROM messages WHERE clientMessageId='c_now'"
             )

    assert {:ok, [[source_wake_id]]} =
             DB.query(ctx.db, "SELECT wakeId FROM wakes WHERE prompt='now'")

    assert {:ok, [["k1", "chat_test", "c_now", source_wake_id]]} =
             DB.query(
               ctx.db,
               "SELECT json_extract(sourceClientIdentity,'$.targetSessionKey'), json_extract(sourceClientIdentity,'$.deviceId'), json_extract(sourceClientIdentity,'$.clientMessageId'), json_extract(sourceClientIdentity,'$.sourceWakeId') FROM wakes WHERE wakeId=?1",
               [source_wake_id]
             )

    assert NoticeBatcher.recover(ctx.db) == []

    assert :ok =
             Tightbeam.Ledger.finish(ctx.db, current_seq, "delivered", nil, owner_lease: lease)

    [carrier_id] =
      NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1_000,
        conn_registry: ctx.registry,
        lane_manager: ctx.lane
      )

    assert {:ok, [[turn_seq, ^carrier_id, carrier_prompt]]} =
             DB.query(ctx.db, "SELECT seq,wakeId,prompt FROM turns WHERE wakeId=?1", [carrier_id])

    assert carrier_prompt =~ "earlier source"
    assert carrier_prompt =~ "now"

    assert :binary.match(carrier_prompt, "earlier source") < :binary.match(carrier_prompt, "now")

    assert [%{delivery_wake_id: ^carrier_id, member_state: "included", batch_state: "delivered"}] =
             NoticeBatcher.source_refs(ctx.db, source_wake_id)

    assert {:ok, [[^turn_seq]]} =
             DB.query(ctx.db, "SELECT deliveredTurnSeq FROM wakes WHERE wakeId=?1", [
               source_wake_id
             ])

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE messageId=?1", [message_id])
  end

  test "REST retry of a held REST post keeps one message and reports the carrier turn once it exists",
       ctx do
    Roles.create!(ctx.db, "rest-recipient", "carla", "k1")

    {:appended, current_message} =
      Tightbeam.Projection.append(ctx.db, %{
        session_key: "k1",
        role: "user",
        content: "current running work",
        sender: "session:k1"
      })

    {:ok, current_seq} =
      Tightbeam.Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: current_message.id,
        origin: "session:k1",
        prompt: "current running work"
      })

    assert {:ok, %{seq: ^current_seq, owner_lease: lease}} =
             Tightbeam.Ledger.claim_next(ctx.db, "k1", "rest-held-retry-test")

    Wakes.schedule(ctx.db, %{
      session_key: "k1",
      target_role: "rest-recipient",
      origin: "user:carla",
      prompt: "earlier source",
      due_at: 0,
      class: "blocker"
    })

    body = %{
      verb: "post",
      asUser: "carla",
      sessionKey: "k1",
      params: %{clientMessageId: "c_held", deviceId: "chat_test", content: "held text"}
    }

    first = rest_post(ctx, "tbc_test", body)
    assert first.status == 200

    assert %{
             "result" => %{
               "outcome" => "recorded",
               "sessionKey" => "k1",
               "deviceId" => "chat_test",
               "clientMessageId" => "c_held",
               "messageId" => message_id,
               "turnSeq" => nil
             }
           } = JSON.decode!(first.resp_body)

    early_retry = rest_post(ctx, "tbc_test", body)
    assert early_retry.status == 200

    assert %{
             "result" => %{
               "outcome" => "duplicate",
               "sessionKey" => "k1",
               "deviceId" => "chat_test",
               "clientMessageId" => "c_held",
               "messageId" => ^message_id,
               "turnSeq" => nil
             }
           } = JSON.decode!(early_retry.resp_body)

    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE clientMessageId='c_held'")

    assert :ok =
             Tightbeam.Ledger.finish(ctx.db, current_seq, "delivered", nil, owner_lease: lease)

    [carrier_id] =
      NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1_000,
        conn_registry: ctx.registry,
        lane_manager: ctx.lane
      )

    assert {:ok, [[carrier_turn_seq]]} =
             DB.query(ctx.db, "SELECT seq FROM turns WHERE wakeId=?1", [carrier_id])

    late_retry = rest_post(ctx, "tbc_test", body)

    assert %{
             "result" => %{
               "outcome" => "duplicate",
               "messageId" => ^message_id,
               "turnSeq" => ^carrier_turn_seq
             }
           } = JSON.decode!(late_retry.resp_body)

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE messageId=?1", [message_id])
  end

  test "REST retry does not pull a staged socket post out of the ready-time batch", ctx do
    Roles.create!(ctx.db, "rest-recipient", "carla", "k1")

    {:appended, current_message} =
      Tightbeam.Projection.append(ctx.db, %{
        session_key: "k1",
        role: "user",
        content: "current running work",
        sender: "session:k1"
      })

    {:ok, current_seq} =
      Tightbeam.Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: current_message.id,
        origin: "session:k1",
        prompt: "current running work"
      })

    assert {:ok, %{seq: ^current_seq, owner_lease: lease}} =
             Tightbeam.Ledger.claim_next(ctx.db, "k1", "rest-retry-test")

    Wakes.schedule(ctx.db, %{
      session_key: "k1",
      target_role: "rest-recipient",
      origin: "user:carla",
      prompt: "earlier source",
      due_at: 0,
      class: "blocker"
    })

    socket_post = Gateway.handlers(%{db: ctx.db})["post"]

    assert %{ack: "c_staged"} =
             socket_post.(%{
               session_key: "k1",
               origin: "user:carla",
               params: %{
                 content: "staged text",
                 device_id: "chat_test",
                 client_message_id: "c_staged"
               }
             })

    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")

    body = %{
      verb: "post",
      asUser: "carla",
      sessionKey: "k1",
      params: %{clientMessageId: "c_staged", deviceId: "chat_test", content: "staged text"}
    }

    response = rest_post(ctx, "tbc_test", body)
    assert response.status == 200

    assert %{
             "result" => %{
               "outcome" => "duplicate",
               "messageId" => message_id,
               "turnSeq" => nil
             }
           } = JSON.decode!(response.resp_body)

    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")
    assert {:ok, [[2]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM messages")

    assert {:ok, [[source_wake_id]]} =
             DB.query(ctx.db, "SELECT wakeId FROM wakes WHERE prompt='staged text'")

    assert NoticeBatcher.recover(ctx.db) == []

    assert :ok =
             Tightbeam.Ledger.finish(ctx.db, current_seq, "delivered", nil, owner_lease: lease)

    [carrier_id] =
      NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1_000,
        conn_registry: ctx.registry,
        lane_manager: ctx.lane
      )

    assert {:ok, [[turn_seq, ^carrier_id, carrier_prompt]]} =
             DB.query(ctx.db, "SELECT seq,wakeId,prompt FROM turns WHERE wakeId=?1", [carrier_id])

    assert carrier_prompt =~ "earlier source"
    assert carrier_prompt =~ "staged text"

    assert :binary.match(carrier_prompt, "earlier source") <
             :binary.match(carrier_prompt, "staged text")

    assert {:ok, [[^turn_seq]]} =
             DB.query(ctx.db, "SELECT deliveredTurnSeq FROM wakes WHERE wakeId=?1", [
               source_wake_id
             ])

    assert [%{delivery_wake_id: ^carrier_id, member_state: "included", batch_state: "delivered"}] =
             NoticeBatcher.source_refs(ctx.db, source_wake_id)

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM turns WHERE messageId=(SELECT id FROM messages WHERE clientMessageId='c_staged')"
             )

    retry = rest_post(ctx, "tbc_test", body)

    assert %{
             "result" => %{
               "outcome" => "duplicate",
               "messageId" => ^message_id,
               "turnSeq" => ^turn_seq
             }
           } = JSON.decode!(retry.resp_body)

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE clientMessageId='c_staged'")
  end

  test "REST retry uses the original turn from a directly delivered socket post", ctx do
    socket_post =
      Gateway.handlers(%{db: ctx.db, conn_registry: ctx.registry, lane_manager: ctx.lane})["post"]

    assert %{ack: "c_socket_direct"} =
             socket_post.(%{
               session_key: "k1",
               origin: "user:carla",
               params: %{
                 content: "direct text",
                 device_id: "chat_test",
                 client_message_id: "c_socket_direct"
               }
             })

    body = %{
      verb: "post",
      asUser: "carla",
      sessionKey: "k1",
      params: %{
        clientMessageId: "c_socket_direct",
        deviceId: "chat_test",
        content: "direct text"
      }
    }

    response = rest_post(ctx, "tbc_test", body)
    assert response.status == 200

    assert %{"result" => %{"outcome" => "duplicate", "turnSeq" => turn_seq}} =
             JSON.decode!(response.resp_body)

    assert {:ok, [[^turn_seq]]} = DB.query(ctx.db, "SELECT seq FROM turns")
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM messages")
  end

  @tag :tmp_dir
  test "a checkout refusal keeps its stable code through the real runner and turn wire", %{
    tmp_dir: tmp
  } do
    File.write!(Path.join(tmp, "checkout-case.txt"), "cursor")

    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_checkout_refusal.exs",
      "guarded-gateway-cursor-refusal: ok"
    )
  end

  test "conversational turns stay unattributed and bracket-1 nags reverse-link jobRef only",
       ctx do
    :ok =
      DB.execute(ctx.db, """
      INSERT INTO work_items
        (id, title, ownerUserId, state, routingWakeId, createdByUser, createdAt)
      VALUES ('wi_nag', 'Route me', 'carla', 'open', 'w_nag', 'carla', 1)
      """)

    common = [
      db: ctx.db,
      conn_registry: ctx.registry,
      lane_manager: ctx.lane,
      sender: "process:tightbeam"
    ]

    assert :appended = Gateway.deliver_prompt("k1", "user:carla", "conversation", common)
    assert {:ok, conversation_turn} = Ledger.claim_next(ctx.db, "k1", "conversation-fixture")

    assert :ok =
             Ledger.finish(ctx.db, conversation_turn.seq, "delivered", nil,
               owner_lease: conversation_turn.owner_lease
             )

    assert :appended =
             Gateway.deliver_prompt(
               "k1",
               "process:tightbeam",
               "route it or icebox it",
               Keyword.put(common, :wake_id, "w_nag")
             )

    assert {:ok, rows} =
             DB.query(
               ctx.db,
               "SELECT assignmentId, jobRef FROM turns ORDER BY seq ASC"
             )

    assert rows == [[nil, nil], [nil, "wi_nag"]]
  end

  test "wake_id dedupes the transaction including its second echo", ctx do
    opts = [
      db: ctx.db,
      conn_registry: ctx.registry,
      lane_manager: ctx.lane,
      wake_id: "w_1",
      sender: "agent:caller"
    ]

    assert Gateway.deliver_prompt("k1", "agent:caller", "wake", opts) == :appended
    assert Gateway.deliver_prompt("k1", "agent:caller", "wake", opts) == :duplicate
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM messages")
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId = 'w_1'")
  end

  # @cold_runner_prompt_timeout is 60_000 and ExUnit's default per-test timeout is
  # also 60_000, so the budget would be capped by the test timeout and would report
  # as "test timed out" rather than naming the wait that actually ran out. Raise the
  # ceiling above the budget it contains.
  @tag timeout: 180_000, cold_gateway: true, gateway_split_messages: true, tmp_dir: true
  test "one turn stores and publishes distinct ACP assistant messages as separate records", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_split_messages.exs",
      "guarded-gateway-split-messages: ok"
    )
  end

  @tag timeout: 180_000, cold_gateway: true, tmp_dir: true
  test "a refusal-only turn commits the provider response and one accountable owner notice", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_provider_refusal.exs",
      "guarded-gateway-provider-refusal: ok"
    )
  end

  @tag timeout: 180_000, cold_gateway: true, gateway_mcp_fallback: true, tmp_dir: true
  test "one fake-adapter turn uses the MCP fallback and publishes the golden frame order", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_mcp_fallback.exs",
      "guarded-gateway-mcp-fallback: ok"
    )
  end

  @tag timeout: 180_000, cold_gateway: true, tmp_dir: true
  test "a dispatched Harklight wake records its receipt without blocking the adapter turn", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "gateway_receipt_turn.exs",
      "guarded-gateway-receipt-turn: ok"
    )
  end

  @tag cold_gateway: true, gateway_missing_host: true, tmp_dir: true
  test "a disappeared turn host reaches the socket turn-state payload by name", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_missing_host.exs",
      "guarded-gateway-missing-host: ok"
    )
  end

  # Install a fresh catalog for one {host, harness}, so a test can give two hosts
  # genuinely different entitlements without a provider on either end.
  defp replace_catalog_state(update) do
    :sys.replace_state(ModelCatalog, fn state ->
      updated = update.(state)

      Enum.reduce(updated.entries, updated, fn {key, cache}, acc ->
        if cache == state.entries[key],
          do: acc,
          else: update_in(acc.versions[key], &((&1 || 0) + 1))
      end)
    end)
  end

  defp put_host_catalog_entry(host, harness, overrides) do
    entry =
      Map.merge(
        %{
          family: "seeded",
          context: nil,
          display_name: "Seeded",
          name: "Seeded",
          efforts: [],
          max_input_tokens: 200_000,
          capabilities: %{},
          provider: :anthropic
        },
        overrides
      )

    replace_catalog_state(fn state ->
      update_in(state.entries[{host, harness}].entries, &(&1 ++ [entry]))
    end)
  end

  # A seeded catalog entry names a MODEL and the efforts it offers — the shape
  # `ModelCatalog` really holds, so the stub cannot drift from it.
  defp put_host_catalog(host, harness, models) do
    entries =
      Enum.map(models, fn spec ->
        {family, efforts, provider} =
          case spec do
            {family, efforts, provider} -> {family, efforts, provider}
            {family, efforts} -> {family, efforts, :anthropic}
            family -> {family, [], :anthropic}
          end

        %{
          family: family,
          context: nil,
          display_name: family,
          name: family,
          efforts: efforts,
          max_input_tokens: 200_000,
          capabilities: %{},
          provider: provider
        }
      end)

    replace_catalog_state(fn state ->
      now = state.now.()

      put_in(state.entries[{host, harness}], %{
        entries: entries,
        derived_at: now,
        attempted_at: now,
        reason: nil,
        refreshing: false
      })
    end)
  end

  defp degrade_host_catalog(host, harness, reason) do
    replace_catalog_state(fn state ->
      put_in(state.entries[{host, harness}], %{
        entries: [],
        derived_at: nil,
        attempted_at: state.now.(),
        reason: reason,
        refreshing: true
      })
    end)
  end

  defp stale_host_catalog(host, harness) do
    replace_catalog_state(fn state ->
      now = state.now.()

      update_in(state.entries[{host, harness}], fn cache ->
        %{
          cache
          | derived_at: now - state.ttl_ms - 1,
            attempted_at: now,
            reason: :refresh_failed,
            refreshing: true
        }
      end)
    end)
  end

  defp codex_models do
    JSON.encode!(%{
      models: [
        %{
          slug: "gpt-5.6-sol",
          display_name: "GPT-5.6 Sol",
          supported_reasoning_levels: [
            %{effort: "low"},
            %{effort: "medium"},
            %{effort: "high"},
            %{effort: "xhigh"},
            %{effort: "max"},
            %{effort: "ultra"}
          ]
        },
        %{
          slug: "gpt-5.6-terra",
          display_name: "GPT-5.6 Terra",
          supported_reasoning_levels: [
            %{effort: "low"},
            %{effort: "high"}
          ]
        },
        %{
          slug: "gpt-5.6-nano",
          display_name: "GPT-5.6 Nano",
          supported_reasoning_levels: [%{effort: "turbo"}]
        },
        %{
          slug: "gpt-5.6-classic",
          display_name: "GPT-5.6 Classic",
          supported_reasoning_levels: []
        }
      ]
    })
  end

  # Force every cached entry empty with a given degraded reason, keeping the
  # server's own key set (one per {host, harness}) intact.
  defp empty_catalog(reason) do
    replace_catalog_state(fn state ->
      entries =
        Map.new(state.entries, fn {key, cache} ->
          {key,
           %{
             cache
             | entries: [],
               derived_at: nil,
               attempted_at: state.now.(),
               reason: reason,
               refreshing: true
           }}
        end)

      %{state | entries: entries}
    end)
  end

  defp await_catalog(harness), do: await_host_catalog(Placement.local_host_name(), harness)

  defp await_host_catalog(host, harness, attempts \\ 100)

  defp await_host_catalog(host, harness, attempts) when attempts > 0 do
    case ModelCatalog.get(host, harness, ModelCatalog) do
      {_entries, :fresh} ->
        :ok

      _ ->
        Process.sleep(5)
        await_host_catalog(host, harness, attempts - 1)
    end
  end

  defp await_host_catalog(host, harness, 0),
    do: flunk("catalog did not become fresh: #{harness} on #{host}")

  # @cold_runner_prompt_timeout is 60_000 and ExUnit's default per-test timeout is
  # also 60_000, so the budget would be capped by the test timeout and would report
  # as "test timed out" rather than naming the wait that actually ran out. Raise the
  # ceiling above the budget it contains.
  @tag timeout: 180_000
  @tag cold_gateway: true, gateway_remote_url: true, tmp_dir: true
  test "next turn after set_host delivers the advertised remote URL", ctx do
    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_remote_url.exs",
      "guarded-gateway-remote-url: ok"
    )
  end

  @tag timeout: 180_000
  @tag cold_gateway: true, gateway_dispatch_identity_refresh: true, tmp_dir: true
  test "assignment brief refreshes stale identity at the next turn boundary", ctx do
    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_dispatch_identity_refresh.exs",
      "guarded-gateway-dispatch-identity-refresh: ok"
    )
  end

  @tag timeout: 180_000
  @tag cold_gateway: true, gateway_path_notes: true, tmp_dir: true
  test "delivered turns carry one presence note per handed-on path", ctx do
    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_path_notes.exs",
      "guarded-gateway-path-notes: ok"
    )
  end

  # The provisioning seam, beyond deliver_home: a real turn that
  # provisions a fresh harness session must pin the shared home to the SESSION'S
  # selected model (not the org default), so the adapter offers+accepts it at
  # session/new. Deleting the harness_session pin calls leaves settings.json
  # unwritten on the turn path and fails this — the coverage the deliver_home
  # unit tests alone do not give.
  @tag timeout: 180_000
  @tag cold_gateway: true, gateway_home_pin: true, tmp_dir: true
  test "provisioning a turn pins the shared home to the session's selected model", ctx do
    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_home_pin.exs",
      "guarded-gateway-home-pin: ok"
    )
  end

  # @cold_runner_prompt_timeout is 60_000 and ExUnit's default per-test timeout is
  # also 60_000, so the budget would be capped by the test timeout and would report
  # as "test timed out" rather than naming the wait that actually ran out. Raise the
  # ceiling above the budget it contains.
  @tag timeout: 180_000
  @tag cold_gateway: true, gateway_context_reset: true, tmp_dir: true
  test "a fallback turn appends the context-reset marker between echo and reply", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_context_reset.exs",
      "guarded-gateway-context-reset: ok"
    )
  end

  @tag cold_gateway: true, gateway_reattach: true, tmp_dir: true
  test "reattach pushes the canonical record without requiring an owner read", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_reattach.exs",
      "guarded-gateway-reattach: ok"
    )
  end

  @tag cold_gateway: true, gateway_reattach_mode_failure: true, tmp_dir: true
  test "reattach mode refusal fails the turn without fallback or prompting", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_reattach_mode_failure.exs",
      "guarded-gateway-reattach-mode-failure: ok"
    )
  end

  @tag cold_gateway: true, gateway_reattach_projection_failure: true, tmp_dir: true
  test "Codex projection refusal on reattach preserves the pointer", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_reattach_projection_failure.exs",
      "guarded-gateway-reattach-projection-failure: ok"
    )
  end

  @tag cold_gateway: true, gateway_unknown_default: true, tmp_dir: true
  test "unknown new-session paths keep and capture the harness default", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "live_base_gateway_unknown_default.exs",
      "guarded-gateway-unknown-default: ok"
    )
  end

  # Captured from turns.error for Omarchy Ask PO turn 120945 on September 6,
  # 2026 at 13:50:30 PT. The provider supplied no timezone for its retry date.
  @quota_message "You've hit your usage limit. Visit https://chatgpt.com/codex/settings/usage to purchase more credits or try again at Sep 13th, 2026 6:39 AM."
  for {label, reason, expected} <- [
        {"nested quota message",
         %{
           "code" => -32603,
           "message" => "Internal error",
           "data" => %{"codexErrorInfo" => "usageLimitExceeded", "message" => @quota_message}
         }, "Internal error " <> @quota_message},
        {"details", %{"message" => "Internal error", "data" => %{"details" => "auth expired"}},
         "Internal error auth expired"},
        {"message and details",
         %{
           "message" => "Internal error",
           "data" => %{"message" => "quota", "details" => "retry later"}
         }, "Internal error quota retry later"},
        {"string data", %{"message" => "Internal error", "data" => "retry later"},
         "Internal error retry later"},
        {"string reason", "provider unavailable", "provider unavailable"},
        {"empty nested message",
         %{
           "message" => "Internal error",
           "data" => %{"message" => "", "details" => "retry later"}
         }, "Internal error retry later"},
        {"false details", %{"message" => "Internal error", "data" => %{"details" => false}},
         "Internal error"},
        {"fallback", %{"code" => -32603}, inspect(%{"code" => -32603})}
      ] do
    @tag error_reason: reason,
         expected_error: expected,
         cold_gateway: true,
         gateway_error_markers: true,
         tmp_dir: true
    test "a failed turn publishes #{label} as a chat marker and a terminal state", ctx do
      File.write!(
        Path.join(ctx.tmp_dir, "error-case.json"),
        JSON.encode!(%{reason: ctx.error_reason, expected: ctx.expected_error})
      )

      Tightbeam.GuardRuntimeFixture.run!(
        ctx.tmp_dir,
        "live_base_gateway_error_markers.exs",
        "guarded-gateway-error-markers: ok"
      )
    end
  end

  # A first assignment turn that fails reaches its opener: one notice with the
  # exact marker sentence, through the real runner and terminal record. A
  # model's request-rate 429 is recorded against that model, not the harness.
  @tag cold_gateway: true, tmp_dir: true
  test "a failed first assignment turn notifies its opener once with the verbatim reason", ctx do
    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_failure_notice.exs",
      "guarded-gateway-failure-notice: ok"
    )
  end

  # A session-setup failure the adapter carries keeps its
  # legacy reason for turns.error, the marker and health, while the
  # harness_turn_error record keeps the harness's own code, message and data.
  @tag cold_gateway: true, gateway_error_markers: true, tmp_dir: true
  test "a setup failure records the adapter's original refusal beside its reason", ctx do
    File.write!(
      Path.join(ctx.tmp_dir, "error-case.json"),
      JSON.encode!(%{mode: "setup_diagnosed"})
    )

    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_error_markers.exs",
      "guarded-gateway-error-markers: ok"
    )
  end

  @tag error_reason: nil,
       expected_error: nil,
       cold_gateway: true,
       gateway_error_markers: true,
       tmp_dir: true
  test "a pre-dispatch prompt failure preserves its cause and never fabricates success", ctx do
    File.write!(
      Path.join(ctx.tmp_dir, "error-case.json"),
      JSON.encode!(%{mode: "pre_dispatch"})
    )

    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_error_markers.exs",
      "guarded-gateway-error-markers: ok"
    )
  end

  # AC6 (spec 1ae8fa52 §O6/I7+I9). O6 RATIFIES the existing turn-path refuse-by-name
  # (`unonboarded_refusal`): a turn onto a {host, harness} whose catalog health is
  # `unavailable({:needs_onboarding, :missing})` is refused with the EXACT
  # `tightbeam onboard <provider>` remedy — the same sentence boot
  # prints — and that refusal FAILS-TELLS-RECORDS (I9): a failed turn (the runner returns
  # an error with a terminal publish, never a hold/park), the named reason in the
  # `[turn failed]` chat marker, and a `harness_turn_error` lifecycle event, with the
  # engine never reaching the session/prompt stages (it dies at :checkout, the pre-engine
  # stage a missing credential kills). The spawn seam is pinned separately
  # (spinup_test / "spawn refusal names every where host, harness, cause, and remedy");
  # this pins the turn seam — the AC6 intersection that previously had only generic
  # turn-failure coverage (see "a failed turn publishes its reason as a chat marker").
  @tag :cold_gateway
  @tag :gateway_checkout_refusal
  @tag :tmp_dir
  test "a turn onto a needs_onboarding host is refused by name and fails-tells-records", ctx do
    File.write!(Path.join(ctx.tmp_dir, "checkout-case.txt"), "missing")

    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_checkout_refusal.exs",
      "guarded-gateway-checkout-refusal: ok"
    )
  end

  @tag :cold_gateway
  @tag :gateway_checkout_refusal
  @tag :tmp_dir
  test "turns on a disabled route fail and tell the opener without checking out an adapter",
       ctx do
    File.write!(Path.join(ctx.tmp_dir, "checkout-case.txt"), "disabled-route")

    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_checkout_refusal.exs",
      "guarded-gateway-checkout-refusal: ok"
    )
  end

  @tag :cold_gateway
  @tag :gateway_checkout_refusal
  @tag :tmp_dir
  test "a Pi turn uses its persisted local-openai provider in the onboarding remedy", ctx do
    File.write!(Path.join(ctx.tmp_dir, "checkout-case.txt"), "pi-local")

    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_checkout_refusal.exs",
      "guarded-gateway-checkout-refusal: ok"
    )
  end

  # AC6 (spec 1ae8fa52 §O6), the present-but-unverified clause: a host whose credential
  # is present-and-live but whose harness cannot execute surfaces as catalog `fresh` +
  # broken executability (spec O1/AC1), which is NOT `needs_onboarding`. Such a turn MUST
  # NOT be refused with the onboarding remedy — "run onboard" would be false, the
  # credential is already present. Here the observable precondition is reproduced directly:
  # a FRESH catalog for testhost/claude while checkout is broken. `unonboarded_refusal`
  # reads `fresh`, returns `:not_applicable`, and the turn's reason stays its real
  # executability/adapter gap. This guards the `:fresh` axis of I7's narrow `:missing`
  # match; the `:credential_server_unavailable` transient axis is guarded by the next test
  # (the two together pin that I7 refuses on `:missing` specifically, never the wildcard).
  @tag :cold_gateway
  @tag :gateway_checkout_refusal
  @tag :tmp_dir
  @tag :gateway_checkout_fresh
  test "a turn on a fresh-but-unexecutable host is not misrouted to the onboarding remedy",
       ctx do
    File.write!(Path.join(ctx.tmp_dir, "checkout-case.txt"), "fresh")

    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_checkout_refusal.exs",
      "guarded-gateway-checkout-refusal: ok"
    )
  end

  # Error fidelity: an open adapter circuit tells the caller why it
  # opened -- count, dying generation and redacted exit -- through the real runner,
  # lifecycle record and health observation, never the raw secret.
  @tag :cold_gateway
  @tag :gateway_checkout_refusal
  @tag :tmp_dir
  test "a degraded checkout names the circuit's failure count and redacted cause", ctx do
    File.write!(Path.join(ctx.tmp_dir, "checkout-case.txt"), "degraded-cause")

    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_checkout_refusal.exs",
      "guarded-gateway-checkout-refusal: ok"
    )
  end

  # AC6 / I7 (spec 1ae8fa52 §O6), the r4.2 narrowing guard: I7 refuses ONLY on `:missing`
  # (the credential store AFFIRMATIVELY answering "absent"), NEVER on the wildcard
  # `{:needs_onboarding, _}`. The `:credential_server_unavailable` transient means "could
  # not ASK" — the Credentials server was momentarily unreachable — and MUST NOT be
  # misrouted into a false onboarding remedy: telling an operator to `onboard` when the
  # real fault is a down credential server aims them at the wrong repair (the misrouting
  # hazard r4.2 names, and gateway.ex:4108-4116 guards with the narrow match). A turn whose
  # turn-seam catalog health is that transient (checkout also broken) is refused by its
  # real executability gap, never the onboarding remedy. This is the turn-seam axis Test A
  # (`:missing`) and Test B (`:fresh`) leave uncovered: a regression reverting
  # gateway.ex:4117 `:missing` back to the wildcard `{:needs_onboarding, _}` passes both of
  # them but goes RED here. (The 29 adapter-heal arenas cover the SPAWN path's
  # credential_status, gateway.ex:4160 — a different seam from unonboarded_refusal.)
  @tag :cold_gateway
  @tag :gateway_checkout_refusal
  @tag :tmp_dir
  test "a turn on a credential-server-unavailable transient is not misrouted to the onboarding remedy",
       ctx do
    File.write!(Path.join(ctx.tmp_dir, "checkout-case.txt"), "transient")

    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_checkout_refusal.exs",
      "guarded-gateway-checkout-refusal: ok"
    )
  end

  # O6 reactive fix (spec 1ae8fa52) — THE INCIDENT PATH (G3 flatten). Guards A/B/C all force
  # :checkout, but the incident 401s at :prompt: an expired/rejected credential 401s at
  # API-call time, so checkout AND session SUCCEED (the harness holds a token) and catalog
  # health is still `:fresh` — a health lookup is blind to it (reviewer-3 confirmed real expiry
  # is storage-blind). The common-path guarantee here: the operator reads the auth error as
  # human PROSE, never a raw inspected ACP map (G3 error_sentence flatten). RED-before-green:
  # without the flatten, error_sentence inspects the map (`=>`/`%{` markers reach chat). The
  # precise re-onboard NAMING of this health-blind :prompt 401 is the HELD option-a piece
  # (auth-shape detection), pending the PO's a-vs-b ruling; it lands on top without changing
  # this seam (preserved on branch o6-prompt401-naming-built).
  @tag :cold_gateway
  @tag :gateway_prompt_auth
  @tag :tmp_dir
  test "an expired-credential turn 401ing at :prompt (fresh health) flattens the raw ACP map to prose (G3)",
       ctx do
    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_prompt_auth.exs",
      "guarded-gateway-prompt-auth: ok"
    )
  end

  test "identity relearn reports a non-conflict git failure legibly", ctx do
    base_dir = role_test_base("identity-relearn-failure")
    Identity.init!(base_dir)
    live = Identity.live_revision!(base_dir)
    hook = Path.join([base_dir, "identity", ".git", "hooks", "pre-merge-commit"])

    File.write!(hook, """
    #!/bin/sh
    echo "pre-merge policy rejected relearn" >&2
    exit 1
    """)

    File.chmod!(hook, 0o755)
    relearn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-relearn"]

    assert %{
             state: "relearn-failed",
             code: "relearn_failed",
             message: message,
             live_revision: ^live
           } =
             relearn.(%{
               origin: "user:carla",
               params: %{}
             })

    assert message =~ "pre-merge policy rejected relearn"
  end

  test "served stamp failure after Git publication keeps marker pending until replay", ctx do
    alias Tightbeam.AdminProjection
    base_dir = role_test_base("served-stamp-replay")
    Identity.init!(base_dir)
    :ok = AdminProjection.bootstrap_served(ctx.db, base_dir)
    prior_live = Identity.live_revision!(base_dir)
    prior_stamp = AdminProjection.stamped_item(ctx.db, "identity", "served")
    handlers = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))

    :ok =
      DB.execute(ctx.db, """
      CREATE TRIGGER fixture_refuse_served_stamp BEFORE INSERT ON admin_projection_versions
      WHEN NEW.resource = 'identity'
      BEGIN SELECT RAISE(ABORT, 'synthetic served stamp failure'); END;
      """)

    call = %{
      verb: "learn",
      invocation_id: "fixture-served-stamp-replay",
      origin: "user:carla",
      params: %{name: "agentic-engineering"}
    }

    assert %{code: "projection_stamp_failed"} = handlers["learn"].(call)
    published = Identity.live_revision!(base_dir)
    refute published == prior_live
    assert AdminProjection.stamped_item(ctx.db, "identity", "served") == prior_stamp

    assert %{state: "pending", candidate_revision: ^published} =
             AdminProjection.identity_publication_marker_by_invocation(ctx.db, call.invocation_id)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM admin_projection_faults WHERE resource = 'identity'",
               []
             )

    :ok = DB.execute(ctx.db, "DROP TRIGGER fixture_refuse_served_stamp")
    assert %{state: "published", live_revision: ^published} = handlers["learn"].(call)
    assert Identity.live_revision!(base_dir) == published

    assert %{state: "accepted"} =
             AdminProjection.identity_publication_marker_by_invocation(ctx.db, call.invocation_id)

    stamp = AdminProjection.stamped_item(ctx.db, "identity", "served")
    assert stamp["liveRevision"] == published
    assert stamp["rowVersion"] == prior_stamp["rowVersion"] + 1

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM admin_projection_faults WHERE resource = 'identity'",
               []
             )

    assert %{state: "published", live_revision: ^published} = handlers["learn"].(call)
    assert AdminProjection.stamped_item(ctx.db, "identity", "served") == stamp
  end

  test "turn end performs no identity staleness query", ctx do
    session = create_session(ctx.db, "agent:terminal-no-staleness", "carla")
    ensure_global_registry()

    :ok =
      DB.execute(ctx.db, "ALTER TABLE admin_projection_versions RENAME TO identity_out_of_reach")

    try do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok =
                   Gateway.terminal_publisher_for_test(ctx.db).(%{
                     session_key: session.session_key,
                     message_id: "terminal-no-staleness",
                     status: "delivered",
                     seq: 1
                   })
        end)

      refute log =~ "admin_projection_versions"
      refute log =~ "identity_out_of_reach"
    after
      :ok =
        DB.execute(
          ctx.db,
          "ALTER TABLE identity_out_of_reach RENAME TO admin_projection_versions"
        )
    end
  end

  test "identity staleness alarm counts only active post-publication turns and dedupes by revision day",
       ctx do
    base_dir = role_test_base("identity-staleness-alarm")
    assert :initialized = Identity.init!(base_dir)
    :ok = Tightbeam.AdminProjection.bootstrap_served(ctx.db, base_dir)
    ensure_main_session(ctx.db, "carla")
    ensure_global_registry()

    {:ok, [[item, published_at]]} =
      DB.query(
        ctx.db,
        "SELECT item, updatedAt FROM admin_projection_versions " <>
          "WHERE resource = 'identity' AND primaryKey = 'served'"
      )

    %{"liveRevision" => revision} = JSON.decode!(item)
    now = System.system_time(:millisecond)

    assert :current = Gateway.identity_staleness_alarm_for_test(ctx.db, now)
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")

    create = fn key, stamped_revision ->
      session = create_session(ctx.db, key, "carla")

      if is_binary(stamped_revision),
        do: Org.set_identity_revision(ctx.db, key, stamped_revision)

      session
    end

    terminal_turn = fn session, started_at ->
      {:ok, seq} =
        Ledger.enqueue(ctx.db, %{
          session_key: session.session_key,
          message_id: "identity-staleness-#{session.session_key}-#{started_at}",
          origin: "user:carla",
          prompt: "fixture"
        })

      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE turns SET status = 'delivered', startedAt = ?2, endedAt = ?2 WHERE seq = ?1",
          [seq, started_at]
        )

      seq
    end

    late_one = create.("agent:identity-late-one", "older-revision")
    late_two = create.("agent:identity-late-two", nil)
    quiet = create.("agent:identity-quiet", "older-revision")
    early = create.("agent:identity-early", "older-revision")
    current = create.("agent:identity-current", revision)
    retired = create.("agent:identity-retired", "older-revision")

    first_seq = terminal_turn.(late_one, published_at)
    terminal_turn.(late_two, published_at + 1)
    terminal_turn.(early, published_at - 1)
    terminal_turn.(current, published_at + 1)
    terminal_turn.(retired, published_at + 1)
    Org.retire(ctx.db, retired.session_key, "test:identity-staleness", now)

    assert Org.get(ctx.db, quiet.session_key).state == "active"

    # A terminal publication must not even read identity staleness state.
    # Removing its source table makes any staleness query observable, including
    # a failure swallowed by the publisher's best-effort boundary.
    :ok =
      DB.execute(ctx.db, "ALTER TABLE admin_projection_versions RENAME TO identity_out_of_reach")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok =
                 Gateway.terminal_publisher_for_test(ctx.db).(%{
                   session_key: late_one.session_key,
                   message_id: "identity-staleness-publish",
                   status: "delivered",
                   seq: first_seq
                 })
      end)

    :ok =
      DB.execute(ctx.db, "ALTER TABLE identity_out_of_reach RENAME TO admin_projection_versions")

    refute log =~ "identity_out_of_reach"
    refute log =~ "admin_projection_versions"
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")

    # Exercise the actual scheduler message handler after publication and a
    # post-publication turn, without sleeping for the production interval.
    tick_state = %{
      identity_staleness_check: fn -> Gateway.identity_staleness_alarm_for_test(ctx.db, now) end,
      identity_staleness_interval_ms: :timer.hours(1)
    }

    assert {:noreply, ^tick_state} =
             Tightbeam.Wakes.handle_info(:identity_staleness_check, tick_state)

    assert {:ok, [[target, owner, prompt, "process:tightbeam", 0]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey, ownerUserId, prompt, origin, targetGate FROM wakes"
             )

    assert target == Org.personal_session_key("carla")
    assert owner == "carla"

    assert prompt ==
             "Identity staleness: active sessions late for published revision #{revision}: 2."

    for session <- [late_one, late_two, quiet, early, current, retired] do
      refute prompt =~ session.session_key
    end

    assert :already_notified = Gateway.identity_staleness_alarm_for_test(ctx.db, now)
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")

    # wi_0b608f33: once today's notice exists, a tick does not count late
    # sessions again. With the turn history out of reach, any count would fail.
    assert :ok = DB.execute(ctx.db, "ALTER TABLE turns RENAME TO turns_out_of_reach")

    try do
      assert {:noreply, ^tick_state} =
               Tightbeam.Wakes.handle_info(:identity_staleness_check, tick_state)

      assert :already_notified = Gateway.identity_staleness_alarm_for_test(ctx.db, now)
    after
      assert :ok = DB.execute(ctx.db, "ALTER TABLE turns_out_of_reach RENAME TO turns")
    end

    next_revision = "next-published-revision"
    next_published_at = published_at + 10_000
    next_item = item |> JSON.decode!() |> Map.put("liveRevision", next_revision) |> JSON.encode!()

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE admin_projection_versions SET item = ?1, updatedAt = ?2 " <>
          "WHERE resource = 'identity' AND primaryKey = 'served'",
        [next_item, next_published_at]
      )

    terminal_turn.(late_one, next_published_at)

    assert {:scheduled, 1, ^next_revision} =
             Gateway.identity_staleness_alarm_for_test(ctx.db, now)

    assert {:scheduled, 1, ^next_revision} =
             Gateway.identity_staleness_alarm_for_test(ctx.db, now + 86_400_000)

    assert {:ok, [[3]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")
  end

  # wi_0b608f33: publication/timer checks must not need the
  # database writer: while the writer is busy with something slow, a turn end
  # still learns that today's notice exists, and also that nobody is late.
  test "identity staleness timer check answers while the database writer is busy",
       _ctx do
    base_dir =
      System.tmp_dir!()
      |> Path.join("tightbeam-staleness-reader-#{System.unique_integer([:positive])}")
      |> Tightbeam.LiveBaseAdmission.canonical!()

    File.mkdir_p!(base_dir)
    on_exit(fn -> File.rm_rf!(base_dir) end)

    payload_root = Path.join(base_dir, "payload")
    File.mkdir_p!(Path.join(payload_root, "ebin"))
    File.mkdir_p!(Path.join(payload_root, "priv"))
    File.write!(Path.join(payload_root, "priv/staleness-reader-test"), "test payload")

    {:ok, manifest} =
      Tightbeam.LiveBaseGuard.generate_manifest(Tightbeam.LiveBasePayload.files!(payload_root))

    File.write!(Path.join(payload_root, "build-manifest.json"), JSON.encode!(manifest))

    db =
      start_supervised!(
        Supervisor.child_spec(
          {DB,
           path: Path.join(base_dir, "state.db"),
           name: nil,
           guard_inputs: [],
           payload_root: payload_root},
          id: {:staleness_reader, System.unique_integer([:positive])}
        )
      )

    :ok = ensure_all_schemas(db)
    :ok = DB.execute(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('carla',1,1)")
    identity_base = role_test_base("identity-staleness-reader")
    assert :initialized = Identity.init!(identity_base)
    :ok = Tightbeam.AdminProjection.bootstrap_served(db, identity_base)
    ensure_main_session(db, "carla")
    ensure_global_registry()

    {:ok, [[item, published_at]]} =
      DB.query(
        db,
        "SELECT item, updatedAt FROM admin_projection_versions " <>
          "WHERE resource = 'identity' AND primaryKey = 'served'"
      )

    %{"liveRevision" => revision} = JSON.decode!(item)
    now = System.system_time(:millisecond)

    hold_writer = fn ->
      parent = self()

      writer =
        Task.async(fn ->
          DB.transaction(db, fn _txn ->
            send(parent, {:writer_held, self()})

            receive do
              :release -> :released
            after
              10_000 -> raise "writer was not released"
            end
          end)
        end)

      assert_receive {:writer_held, owner}, 5_000
      {writer, owner}
    end

    check_while_held = fn ->
      {writer, owner} = hold_writer.()
      check = Task.async(fn -> Gateway.identity_staleness_alarm_for_test(db, now) end)
      answered = Task.yield(check, 2_000)
      send(owner, :release)
      assert {:ok, :released} = Task.await(writer, 5_000)
      answered || {:late, Task.await(check, 5_000)}
    end

    # Nobody is late.
    assert {:ok, :current} = check_while_held.()

    late = create_session(db, "agent:identity-reader-late", "carla")
    Org.set_identity_revision(db, late.session_key, "older-revision")

    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: late.session_key,
        message_id: "identity-staleness-reader-#{System.unique_integer([:positive])}",
        origin: "user:carla",
        prompt: "fixture"
      })

    {:ok, _} =
      DB.query(
        db,
        "UPDATE turns SET status = 'delivered', startedAt = ?2, endedAt = ?2 WHERE seq = ?1",
        [seq, published_at + 1]
      )

    # Somebody is late and no notice exists yet: this one needs the writer.
    assert {:scheduled, 1, ^revision} = Gateway.identity_staleness_alarm_for_test(db, now)

    # Today's notice exists: every later tick answers without the writer.
    assert {:ok, :already_notified} = check_while_held.()
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM wakes")
  end

  # wi_47c7e2eb: this count runs in the database writer at every turn end. It
  # reads one turn per late session, the newest started one, however long the
  # session's history is. Before, it read every turn of every late session, and
  # a publication on a large org stalled the writer for seconds per turn end.
  test "identity staleness alarm decides each session by its newest started turn alone", ctx do
    base_dir = role_test_base("identity-staleness-bounded")
    assert :initialized = Identity.init!(base_dir)
    :ok = Tightbeam.AdminProjection.bootstrap_served(ctx.db, base_dir)
    ensure_main_session(ctx.db, "carla")
    ensure_global_registry()

    {:ok, [[item, published_at]]} =
      DB.query(
        ctx.db,
        "SELECT item, updatedAt FROM admin_projection_versions " <>
          "WHERE resource = 'identity' AND primaryKey = 'served'"
      )

    %{"liveRevision" => revision} = JSON.decode!(item)
    now = System.system_time(:millisecond)

    turn = fn session, status, started_at ->
      {:ok, seq} =
        Ledger.enqueue(ctx.db, %{
          session_key: session.session_key,
          message_id: "identity-staleness-bounded-#{System.unique_integer([:positive])}",
          origin: "user:carla",
          prompt: "fixture"
        })

      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE turns SET status = ?2, startedAt = ?3, endedAt = ?3 WHERE seq = ?1",
          [seq, status, started_at]
        )
    end

    behind = fn key ->
      session = create_session(ctx.db, key, "carla")
      Org.set_identity_revision(ctx.db, key, "older-revision")
      session
    end

    # A long history before the publication, then one turn after it: late.
    late = behind.("agent:identity-bounded-late")
    for offset <- 50..1//-1, do: turn.(late, "delivered", published_at - offset)
    turn.(late, "delivered", published_at + 1)

    # Late, with turns still waiting behind the one that ran.
    queued_behind = behind.("agent:identity-bounded-queued")
    turn.(queued_behind, "delivered", published_at + 1)
    turn.(queued_behind, "queued", nil)
    turn.(queued_behind, "queued", nil)

    # Only history from before the publication, however much: not late.
    quiet = behind.("agent:identity-bounded-quiet")
    for offset <- 50..1//-1, do: turn.(quiet, "delivered", published_at - offset)

    # Never started a turn at all: not late.
    idle = behind.("agent:identity-bounded-idle")
    turn.(idle, "queued", nil)

    # The newest started turn decides. Turns of one session start in `seq`
    # order, so an older turn carrying a later start time is not a state the
    # ledger produces; this row exists to show the count does not look past
    # the newest started turn into the session's history.
    newest_decides = behind.("agent:identity-bounded-newest")
    turn.(newest_decides, "delivered", published_at + 1)
    turn.(newest_decides, "delivered", published_at - 1)

    assert {:scheduled, 2, ^revision} = Gateway.identity_staleness_alarm_for_test(ctx.db, now)

    assert {:ok, [[prompt]]} = DB.query(ctx.db, "SELECT prompt FROM wakes")

    assert prompt ==
             "Identity staleness: active sessions late for published revision #{revision}: 2."

    for session <- [late, queued_behind, quiet, idle, newest_decides],
        do: refute(prompt =~ session.session_key)
  end

  test "learn and unlearn reload all law and unlearn names durable references", ctx do
    case ConnRegistry.start_link(name: Tightbeam.ConnRegistry) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    base_dir = role_test_base("learn-unlearn")
    Identity.init!(base_dir)
    handlers = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))
    learn = handlers["learn"]
    unlearn = handlers["unlearn"]
    retire = handlers["retire"]

    assert %{state: "published", kungfu: "agentic-engineering", live_revision: revision} =
             learn.(%{origin: "user:carla", params: %{name: "agentic-engineering"}})

    assert revision == Identity.live_revision!(base_dir)
    assert Archetypes.get("agentic-engineering.coder").name == "agentic-engineering.coder"
    assert Rails.statutes?()
    assert :persistent_term.get(Rules, []) != []

    active =
      Org.create(ctx.db, %{
        session_key: "agent:bundle-active",
        display_name: "Bundle active",
        owner_user_id: "carla",
        origin: "user:carla",
        principal: {:user, "carla"},
        archetype: "agentic-engineering.coder",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    retired =
      Org.create(ctx.db, %{
        session_key: "agent:bundle-retired",
        display_name: "Bundle retired",
        owner_user_id: "carla",
        origin: "user:carla",
        principal: {:user, "carla"},
        archetype: "agentic-engineering.coder",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })
      |> then(&Org.retire(ctx.db, &1.session_key, "test:gateway", 1_000))

    assert %{
             state: "referenced",
             code: "kungfu_referenced",
             message: message,
             sessions: sessions,
             setting: nil
           } = unlearn.(%{origin: "user:carla", params: %{name: "agentic-engineering"}})

    # Only the live session blocks; the retired one is history.
    assert message =~ active.session_key
    refute message =~ retired.session_key

    assert Enum.map(sessions, &{&1.session_key, &1.state}) ==
             [{active.session_key, "active"}]

    assert %{retired_session_keys: [active_key]} =
             retire.(%{
               origin: "user:carla",
               principal: {:user, "carla"},
               session_key: active.session_key,
               params: %{}
             })

    assert active_key == active.session_key

    :ok = Org.put_setting(ctx.db, "default-archetype", "agentic-engineering.coder")

    assert %{
             state: "referenced",
             sessions: [],
             setting: "agentic-engineering.coder",
             message: setting_message
           } =
             unlearn.(%{origin: "user:carla", params: %{name: "agentic-engineering"}})

    assert setting_message =~ "default-archetype setting: agentic-engineering.coder"
    :ok = Org.put_setting(ctx.db, "default-archetype", "default")

    assert %{state: "published", kungfu: "agentic-engineering"} =
             unlearn.(%{origin: "user:carla", params: %{name: "agentic-engineering"}})

    assert is_nil(Rules.reaction_policy("assignment-inactivity"))

    assert Archetypes.get("agentic-engineering.coder") == nil
    refute Rails.statutes?()
    assert :persistent_term.get(Rules, []) == []

    # History keeps the names it ran under; nothing was rewritten.
    for key <- [active.session_key, retired.session_key] do
      assert %{state: "retired", archetype: "agentic-engineering.coder"} = Org.get(ctx.db, key)
    end
  end

  test "kungfu list reports shipped bundles and their offer metadata",
       ctx do
    base_dir = role_test_base("kungfu-list")
    list = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["kungfu-list"]

    assert %{bundles: bundles} = list.(%{origin: "agent:k1", params: %{}})

    assert %{
             purpose: purpose,
             phrases: phrases,
             root_archetype: "agentic-engineering.orchestrator"
           } = Enum.find(bundles, &(&1.name == "agentic-engineering"))

    assert %{
             purpose:
               "Share generic event subscription tools, a read-only Matrix event watcher and a Discord bot watcher that can post replies.",
             phrases: [],
             root_archetype: "default"
           } = Enum.find(bundles, &(&1.name == "sentinels"))

    assert %{root_archetype: "uncle-enzo.exec"} = Enum.find(bundles, &(&1.name == "uncle-enzo"))

    assert Enum.sort(Enum.map(bundles, & &1.name)) == [
             "agentic-engineering",
             "sentinels",
             "uncle-enzo"
           ]

    assert purpose =~ "turn product ideas and bug reports into shipped software"
    assert "I want my code reviewed before it merges." in phrases

    # The point of phrases is DISCRIMINATION: a phrase another domain's bundle could
    # honestly claim buys nothing. This one could only be a software-engineering bundle.
    refute Enum.any?(phrases, &(&1 == "I keep losing track of what I asked for."))
  end

  test "every unlearn reference kind supplies supported commands that clear it", ctx do
    ensure_global_registry()
    base_dir = role_test_base("unlearn-reference-property")
    learn_engineering_identity_without_apply_fixture_skills!(base_dir)
    handlers = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))

    active =
      Org.create(ctx.db, %{
        session_key: "agent:clear-active",
        display_name: "Clear active",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    retired =
      Org.create(ctx.db, %{
        session_key: "agent:clear-retired",
        display_name: "Clear retired",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })
      |> then(&Org.retire(ctx.db, &1.session_key, "test:gateway", 1_000))

    main =
      Org.create(ctx.db, %{
        session_key: Org.personal_session_key("bundle-owner"),
        display_name: "Bundle owner main",
        kind: "main",
        is_built_in: true,
        owner_user_id: "bundle-owner",
        origin: "user:bundle-owner",
        archetype: "agentic-engineering.coder",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    Org.append_pointer(ctx.db, main.session_key, "bundle-main-resident", "created")
    start_lane!(ctx.db, main.session_key)
    adapter = start_supervised!({IdentityApplyAdapterStub, self()})
    start_supervised!({CoordinatorStub, {adapter, self()}})
    :ok = Org.put_setting(ctx.db, "default-archetype", "agentic-engineering.coder")

    assert %{state: "referenced", references: references} =
             handlers["unlearn"].(%{
               origin: "user:carla",
               params: %{name: "agentic-engineering"}
             })

    assert MapSet.new(Enum.map(references, & &1.kind)) == MapSet.new(["session", "setting"])
    assert Enum.all?(references, &(&1.clear_commands != []))

    for reference <- references, command <- reference.clear_commands do
      assert Map.has_key?(handlers, command.verb)

      result =
        handlers[command.verb].(
          Map.merge(command, %{origin: "user:carla", principal: {:user, "carla"}})
        )

      refute result[:code], inspect({reference, command, result})
    end

    refute Enum.any?(references, &(&1[:session_key] == retired.session_key))
    # Retiring clears a live session's reference and keeps its name as history.
    assert %{state: "retired", archetype: "agentic-engineering.coder"} =
             Org.get(ctx.db, active.session_key)

    assert Org.get(ctx.db, retired.session_key).archetype == "agentic-engineering.coder"
    assert Org.get(ctx.db, main.session_key).archetype == "default"
    assert Org.get(ctx.db, main.session_key).state == "active"
    assert_received {:identity_apply_close, "bundle-main-resident"}

    assert %{state: "published", kungfu: "agentic-engineering"} =
             handlers["unlearn"].(%{
               origin: "user:carla",
               params: %{name: "agentic-engineering"}
             })
  end

  test "an upgraded org clears sessions on the no-longer-shipped engineering bundle and unlearns it",
       ctx do
    ensure_global_registry()
    base_dir = role_test_base("unlearn-unshipped-engineering")
    learn_engineering_identity_without_apply_fixture_skills!(base_dir)

    # The upgraded build ships only priv/kungfu; the org keeps what it learned.
    previous_root = Application.get_env(:tightbeam, :kungfu_bundle_root_dir)

    Application.put_env(
      :tightbeam,
      :kungfu_bundle_root_dir,
      Path.expand("../priv/kungfu", __DIR__)
    )

    on_exit(fn -> Application.put_env(:tightbeam, :kungfu_bundle_root_dir, previous_root) end)

    owner = "fixture-owner"
    origin = "user:#{owner}"
    Devices.add_user(ctx.db, owner, true)
    handlers = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))

    assert %{state: "published"} =
             handlers["learn"].(%{origin: origin, params: %{name: "uncle-enzo"}})

    assert Archetypes.get("agentic-engineering.coder")
    assert Archetypes.get("uncle-enzo.exec")

    active =
      Org.create(ctx.db, %{
        session_key: "agent:unshipped-active",
        display_name: "Unshipped active",
        owner_user_id: owner,
        origin: origin,
        archetype: "agentic-engineering.coder",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    assert %{state: "referenced", references: [reference]} =
             handlers["unlearn"].(%{origin: origin, params: %{name: "agentic-engineering"}})

    assert reference.session_key == active.session_key
    assert Enum.map(reference.clear_commands, & &1.verb) == ["retire"]

    for command <- reference.clear_commands do
      result =
        handlers[command.verb].(Map.merge(command, %{origin: origin, principal: {:user, owner}}))

      refute result[:code], inspect({command, result})
    end

    assert %{state: "retired", archetype: "agentic-engineering.coder"} =
             Org.get(ctx.db, active.session_key)

    assert %{state: "published", kungfu: "agentic-engineering"} =
             handlers["unlearn"].(%{origin: origin, params: %{name: "agentic-engineering"}})

    assert Archetypes.get("agentic-engineering.coder") == nil
    assert Archetypes.get("uncle-enzo.exec")
  end

  test "retired history on an unlearned archetype keeps its name and stays readable", ctx do
    ensure_global_registry()
    base_dir = role_test_base("unlearn-retired-history")
    learn_engineering_identity_without_apply_fixture_skills!(base_dir)
    owner = "history-owner"
    origin = "user:#{owner}"
    principal = {:user, owner}
    Devices.add_user(ctx.db, owner, true)
    handlers = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))

    worker =
      Org.create(ctx.db, %{
        session_key: "agent:history-worker",
        display_name: "History worker",
        owner_user_id: owner,
        origin: origin,
        archetype: "agentic-engineering.coder",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    key = worker.session_key

    assert %{id: assignment_id} =
             handlers["assign"].(%{
               verb: "assign",
               origin: origin,
               principal: principal,
               session_key: key,
               target_role: nil,
               role_fallback: false,
               params: %{subject: "Historical work"}
             })

    assert %{attest: %{id: _}} =
             handlers["attest"].(%{
               origin: "agent:#{key}",
               principal: {:session, key},
               session_key: key,
               params: %{assignment_id: assignment_id, kind: "progress", note: "Underway"}
             })

    {:appended, _message} =
      Tightbeam.Projection.append(ctx.db, %{
        session_key: key,
        role: "assistant",
        content: "Historical turn",
        timestamp: System.system_time(:millisecond),
        sender: "agent:#{key}"
      })

    Org.retire(ctx.db, key, "test:gateway", 1_000)

    # A retired session alone does not block removing its archetype.
    assert %{state: "published", kungfu: "agentic-engineering"} =
             handlers["unlearn"].(%{origin: origin, params: %{name: "agentic-engineering"}})

    assert Archetypes.get("agentic-engineering.coder") == nil
    assert %{state: "retired", archetype: "agentic-engineering.coder"} = Org.get(ctx.db, key)

    read = fn verb, params ->
      result =
        handlers[verb].(%{
          origin: origin,
          principal: principal,
          session_key: params[:session_key],
          target_role: nil,
          params: params
        })

      refute is_map(result) and Map.has_key?(result, :code), inspect({verb, result})
      result
    end

    inspected = read.("inspect", %{})
    assert is_map(inspected)

    transcript = read.("transcript", %{session_key: key})
    assert inspect(transcript) =~ "Historical turn"

    assert inspect(read.("assignments", %{session_key: key})) =~ assignment_id
    assert inspect(read.("assignment-get", %{assignment_id: assignment_id})) =~ key
    assert inspect(read.("attests", %{assignment_id: assignment_id})) =~ "Underway"
    read.("identity-status", %{})

    assert %{"archetype" => "agentic-engineering.coder"} =
             ctx.db |> StateResources.query_session(key) |> StateResources.session()
  end

  # THE CONTRACT, in one test: apply rewrites the Tightbeam-owned skill FILES,
  # stamps the session with the revision the writer returned success for, and then
  # asks the session — through an ordinary prompt — to re-read them. It confirms
  # nothing, waits for nothing, and never speaks to a harness. No adapter stub is
  # started anywhere here: a call into the adapter layer would fail loudly rather
  # than pass quietly.
  test "identity apply refreshes the skill files, stamps, and nudges a started session", ctx do
    base_dir = role_test_base("identity-apply")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    session =
      Org.create(ctx.db, %{
        session_key: "agent:identity-apply",
        display_name: "Identity apply",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        identity_name: "agentic-engineering.coder",
        identity_revision: revision,
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5.6-sol", effort: "medium")
      })

    Org.append_pointer(ctx.db, session.session_key, "thread-stable", "created")
    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
    Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, cwd)
    skill = Path.join(cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")
    old_body = File.read!(skill)

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "new served skill",
        "test"
      )

    # Publishing alone changes nothing on disk. Apply is the whole of the effect.
    assert File.read!(skill) == old_body

    ensure_global_registry()

    {:ok, _ref, nil} =
      ConnRegistry.register(Tightbeam.ConnRegistry, %{
        pid: self(),
        user_id: "carla",
        device_id: "identity-apply-device",
        is_admin: false,
        subscriptions: MapSet.new(["chat"])
      })

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    result = apply.(%{origin: "user:carla", params: %{session_key: session.session_key}})

    assert %{
             status: "complete",
             complete: true,
             applied: [session_key],
             identity_revision: ^next,
             target_session_keys: [target_key],
             results: [
               %{
                 outcome: "applied",
                 files: "materialized",
                 stamp: "committed",
                 prompt_enqueue: "recorded_pending",
                 prompt_delivery: "pending",
                 reread: "unconfirmed",
                 stream_update: "sent",
                 wake_id: wake_id
               }
             ]
           } = result

    assert session_key == session.session_key
    assert target_key == session_key
    assert is_binary(wake_id)

    assert File.read!(skill) == "new served skill"
    assert Org.get(ctx.db, session.session_key).identity_revision == next

    # The pointer is untouched — nothing was closed, loaded, resumed, or rebound.
    assert Org.current_pointer(ctx.db, session.session_key).harness_session_id == "thread-stable"

    # Exactly one stream_updated for the session that reached the stamp.
    assert_receive {:push,
                    %{"type" => "stream_updated", "stream" => %{"sessionKey" => ^session_key}}}

    refute_receive {:push, %{"type" => "stream_updated"}}, 200

    prompt =
      "Your Tightbeam-owned skill files changed to identity revision #{next}.\n" <>
        "Re-read your Tightbeam skills before you continue work. This update does not\n" <>
        "reload your current model context."

    assert [%{wake_id: ^wake_id, state: "pending", prompt: ^prompt}] =
             Tightbeam.Wakes.list_for_session(ctx.db, session_key)

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey=?1", [session_key])
  end

  # T-CONCURRENCY, settled the other way: apply changes FILES, not the world a
  # running turn has already composed, so there is no boundary to wait for and no
  # turn to refuse. A running turn is applied through, not deferred.
  @tag pr230_behavior_repair: true
  test "identity apply proceeds through a running turn without refusing or waiting", ctx do
    base_dir = role_test_base("identity-apply-running")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    session =
      Org.create(ctx.db, %{
        session_key: "agent:identity-apply-running",
        display_name: "Identity apply running",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        identity_name: "agentic-engineering.coder",
        identity_revision: revision,
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5.6-sol", effort: "medium")
      })

    Org.append_pointer(ctx.db, session.session_key, "thread-running", "created")
    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
    Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, cwd)
    alpha = Path.join(cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")
    beta = Path.join(cwd, ".codex/skills/tightbeam__human-communication/SKILL.md")
    old_alpha = File.read!(alpha)

    identity_edit!(
      base_dir,
      "agentic-engineering.coder",
      {:skill, "model-release-intake", false},
      "alpha next",
      "test"
    )

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "human-communication", false},
        "beta next",
        "test"
      )

    assert {:ok, seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: session.session_key,
               message_id: "identity-apply-running-turn",
               origin: "user:carla",
               prompt: "a turn already in flight"
             })

    assert {:ok, %{seq: ^seq, owner_lease: lease}} =
             Ledger.claim_next(ctx.db, session.session_key, "test")

    assert Ledger.running?(ctx.db, session.session_key)

    # What the running turn read BEFORE apply: a complete old document.
    assert File.read!(alpha) == old_alpha

    ensure_global_registry()

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    assert %{status: "complete", applied: [session_key], identity_revision: ^next} =
             apply.(%{origin: "user:carla", params: %{session_key: session.session_key}})

    assert session_key == session.session_key

    # And AFTER: complete new documents. A read spanning the update sees old-then-new
    # per file; no single-revision snapshot is claimed for the turn, and none is owed.
    assert File.read!(alpha) == "alpha next"
    assert File.read!(beta) == "beta next"

    # The turn is untouched: not cancelled, not finished, not bounced.
    assert Ledger.running?(ctx.db, session.session_key)
    assert Org.get(ctx.db, session.session_key).identity_revision == next

    prompt =
      "Your Tightbeam-owned skill files changed to identity revision #{next}.\n" <>
        "Re-read your Tightbeam skills before you continue work. This update does not\n" <>
        "reload your current model context."

    assert [source] =
             Enum.filter(Wakes.list_for_session(ctx.db, session.session_key), fn wake ->
               wake.origin == "process:tightbeam" and wake.prompt == prompt
             end)

    assert source.state == "pending"
    assert NoticeBatcher.source_refs(ctx.db, source.wake_id) == []

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [source.wake_id])

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM turns WHERE sessionKey=?1 AND status='queued'",
               [session.session_key]
             )

    :ok = Ledger.finish(ctx.db, seq, "delivered", nil, owner_lease: lease)

    [carrier_id] =
      NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1_000,
        lane_manager: ctx.lane
      )

    carrier = Wakes.get(ctx.db, carrier_id)

    # The readiness transaction already committed the delivery. Replaying the
    # same carrier must return that message rather than append a second turn.
    assert {:ok, {:duplicate, %{wake_id: ^carrier_id, turn_seq: delivery_seq}}} =
             DB.transaction(ctx.db, fn txn ->
               Gateway.deliver_prompt_in_txn(
                 txn,
                 carrier.session_key,
                 carrier.origin,
                 carrier.prompt,
                 wake_id: carrier.wake_id,
                 sender: carrier.origin,
                 target_gate: carrier,
                 fire_wake_in_txn: true
               )
             end)

    assert {:ok, [[^session_key, delivery_content]]} =
             DB.query(
               ctx.db,
               "SELECT t.sessionKey,m.content FROM turns t JOIN messages m ON m.id=t.messageId WHERE t.seq=?1",
               [delivery_seq]
             )

    assert delivery_content =~ "[from process:tightbeam]"
    assert delivery_content =~ prompt

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [carrier_id])

    assert [%{delivery_wake_id: ^carrier_id, member_state: "included"}] =
             NoticeBatcher.source_refs(ctx.db, source.wake_id)

    assert [] = NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1_000)
  end

  # Regression: spawn creates the harness session LAZILY, so a freshly spawned
  # session has no harness pointer until its first turn. A pointer-less session has
  # nobody to ask, so it gets the files and the stamp and no nudge — but it does
  # reach the applied branch, and its native skill directory is created here even
  # when nothing has ever written one.
  test "identity apply materializes and stamps a never-started session without a nudge", ctx do
    base_dir = role_test_base("identity-apply-unstarted")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    session =
      Org.create(ctx.db, %{
        session_key: "agent:identity-apply-unstarted",
        display_name: "Identity apply unstarted",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        identity_name: "agentic-engineering.coder",
        identity_revision: revision,
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5.6-sol", effort: "medium")
      })

    # No pointer appended: the session has never started. No adapter stub either —
    # nothing here may touch the adapter layer at all.
    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
    File.rm_rf!(Path.join(cwd, ".codex/skills"))
    refute File.dir?(Path.join(cwd, ".codex/skills"))

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "unstarted served skill",
        "test"
      )

    ensure_global_registry()

    {:ok, _ref, nil} =
      ConnRegistry.register(Tightbeam.ConnRegistry, %{
        pid: self(),
        user_id: "carla",
        device_id: "identity-apply-unstarted-device",
        is_admin: false,
        subscriptions: MapSet.new(["chat"])
      })

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    assert %{applied: [session_key], identity_revision: ^next} =
             apply.(%{origin: "user:carla", params: %{session_key: session.session_key}})

    assert session_key == session.session_key

    assert File.read!(Path.join(cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")) ==
             "unstarted served skill"

    stamped = Org.get(ctx.db, session.session_key)
    assert stamped.identity_revision == next
    assert stamped.identity_render_contract == "universal-root-render-v1"
    assert is_binary(stamped.identity_guidance_digest)
    assert Org.current_pointer(ctx.db, session.session_key) == nil

    # The applied branch, so the stream push; but nobody to nudge, so no turn.
    assert_receive {:push,
                    %{"type" => "stream_updated", "stream" => %{"sessionKey" => ^session_key}}}

    assert Ledger.pending_count(ctx.db, session.session_key) == 0
    refute_received {:ensure_lane, _}
  end

  # Selection is the whole of the blast radius. There is no apply-specific root,
  # home, manifest, or discovery rule: the ordinary writer reconciles the ordinary
  # reserved paths of the ordinary selected session, and everything else — the
  # bystander session, product files, non-reserved skills — is byte-identical after.
  test "identity apply touches only the selected session's Tightbeam-owned files", ctx do
    base_dir = role_test_base("identity-apply-selection")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    make = fn key ->
      session =
        Org.create(ctx.db, %{
          session_key: key,
          display_name: key,
          owner_user_id: "carla",
          origin: "user:carla",
          archetype: "agentic-engineering.coder",
          identity_name: "agentic-engineering.coder",
          identity_revision: revision,
          host: "testhost",
          harness: "codex",
          provider: "openai",
          model: Model.new("gpt-5.6-sol", effort: "medium")
        })

      Org.append_pointer(ctx.db, key, "thread-#{key}", "created")
      cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
      Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, cwd)
      {session, cwd}
    end

    {selected, selected_cwd} = make.("agent:apply-selected")
    {bystander, bystander_cwd} = make.("agent:apply-bystander")

    # Files that are not Tightbeam's to write, planted in the SELECTED session's
    # own workdir: a product file, a skill the agent owns, and vendor state.
    product = Path.join(selected_cwd, "README.md")
    mine = Path.join(selected_cwd, ".codex/skills/mine/SKILL.md")
    vendor = Path.join(selected_cwd, ".codex/state.json")
    File.mkdir_p!(Path.dirname(mine))
    File.write!(product, "product source")
    File.write!(mine, "my own skill")
    File.write!(vendor, ~s({"vendor":"state"}))

    bystander_skill =
      Path.join(bystander_cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")

    bystander_body = File.read!(bystander_skill)

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "only the selected session gets this",
        "test"
      )

    ensure_global_registry()

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    assert %{applied: [session_key], identity_revision: ^next} =
             apply.(%{origin: "user:carla", params: %{session_key: selected.session_key}})

    assert session_key == selected.session_key

    assert File.read!(
             Path.join(selected_cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")
           ) ==
             "only the selected session gets this"

    assert File.read!(product) == "product source"
    assert File.read!(mine) == "my own skill"
    assert File.read!(vendor) == ~s({"vendor":"state"})

    assert File.read!(bystander_skill) == bystander_body
    assert Org.get(ctx.db, bystander.session_key).identity_revision == revision
    assert Ledger.pending_count(ctx.db, bystander.session_key) == 0
  end

  test "identity apply --all covers started and never-started sessions in one pass", ctx do
    base_dir = role_test_base("identity-apply-all")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    make = fn key, pointer ->
      session =
        Org.create(ctx.db, %{
          session_key: key,
          display_name: key,
          owner_user_id: "carla",
          origin: "user:carla",
          archetype: "agentic-engineering.coder",
          identity_name: "agentic-engineering.coder",
          identity_revision: revision,
          host: "testhost",
          harness: "codex",
          provider: "openai",
          model: Model.new("gpt-5.6-sol", effort: "medium")
        })

      if pointer, do: Org.append_pointer(ctx.db, key, pointer, "created")
      session
    end

    started = make.("agent:apply-all-started", "thread-started")
    unstarted = make.("agent:apply-all-unstarted", nil)

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "org-wide guidance",
        "test"
      )

    ensure_global_registry()

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    assert %{
             status: "complete",
             applied: applied,
             identity_revision: ^next,
             target_session_keys: target_session_keys,
             results: results
           } =
             apply.(%{origin: "user:carla", params: %{all: true}})

    for key <- [started.session_key, unstarted.session_key], do: assert(key in applied)

    assert target_session_keys ==
             Enum.map(Org.list_for_user(ctx.db, "", true), & &1.session_key)

    assert Enum.all?(results, &(&1.stamp == "committed"))

    # Both are stamped; only the started one is asked to re-read.
    assert Org.get(ctx.db, started.session_key).identity_revision == next
    assert Org.get(ctx.db, unstarted.session_key).identity_revision == next
    assert [%{state: "pending"}] = Tightbeam.Wakes.list_for_session(ctx.db, started.session_key)
    assert Ledger.pending_count(ctx.db, unstarted.session_key) == 0
    assert Org.current_pointer(ctx.db, unstarted.session_key) == nil
  end

  test "identity apply --all preserves completed targets and continues after a writer failure",
       ctx do
    base_dir = role_test_base("identity-apply-all-partial")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    make = fn key, order ->
      session =
        Org.create(ctx.db, %{
          session_key: key,
          display_name: key,
          owner_user_id: "carla",
          origin: "user:carla",
          archetype: "agentic-engineering.coder",
          identity_name: "agentic-engineering.coder",
          identity_revision: revision,
          order_index: order,
          host: "testhost",
          harness: "codex",
          provider: "openai",
          model: Model.new("gpt-5.6-sol", effort: "medium")
        })

      Org.append_pointer(ctx.db, key, "thread-#{order}", "created")
      {session, Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)}
    end

    {first, _first_cwd} = make.("agent:apply-all-partial-first", 701)
    {failed, failed_cwd} = make.("agent:apply-all-partial-failed", 702)
    {last, _last_cwd} = make.("agent:apply-all-partial-last", 703)

    File.mkdir_p!(failed_cwd)
    File.write!(Path.join(failed_cwd, ".codex"), "not a directory")

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "partial pass guidance",
        "test"
      )

    ensure_global_registry()
    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    result = apply.(%{origin: "user:carla", params: %{all: true}})

    assert %{status: "partial", complete: false, identity_revision: ^next} = result
    assert first.session_key in result.target_session_keys
    assert failed.session_key in result.target_session_keys
    assert last.session_key in result.target_session_keys
    assert first.session_key in result.applied
    assert failed.session_key not in result.applied
    assert last.session_key in result.applied

    first_result = Enum.find(result.results, &(&1.session_key == first.session_key))
    failed_result = Enum.find(result.results, &(&1.session_key == failed.session_key))
    last_result = Enum.find(result.results, &(&1.session_key == last.session_key))

    assert first_result.outcome == "applied"
    assert first_result.stamp == "committed"
    assert first_result.prompt_enqueue == "recorded_pending"
    assert failed_result.outcome == "partial"
    assert failed_result.files == "partial_or_unknown"
    assert failed_result.stamp == "not_committed"
    assert failed_result.prompt_enqueue == "not_attempted"
    assert last_result.outcome == "applied"
    assert last_result.stamp == "committed"
    assert last_result.prompt_enqueue == "recorded_pending"
    assert Org.get(ctx.db, first.session_key).identity_revision == next
    assert Org.get(ctx.db, failed.session_key).identity_revision == revision
    assert Org.get(ctx.db, last.session_key).identity_revision == next
  end

  # wi_47c7e2eb: `--all` is a sequence of bounded steps. Each step is durable
  # on its own and the cursor resumes the fixed visiting order.
  test "identity apply --all proceeds in bounded steps that resume from the cursor", ctx do
    base_dir = role_test_base("identity-apply-steps")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)
    keys = for n <- 1..3, do: identity_apply_step_session(ctx.db, "steps-#{n}", revision)

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "stepped guidance",
        "test"
      )

    ensure_global_registry()
    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]
    ordered = identity_apply_visiting_order(ctx.db)
    total = length(ordered)
    assert Enum.all?(keys, &(&1 in ordered))

    first = apply.(%{origin: "user:carla", params: %{all: true, limit: 2}})

    assert %{status: "complete", identity_revision: ^next, total: ^total} = first
    assert first.remaining == total - 2
    assert first.target_session_keys == Enum.take(ordered, 2)
    assert first.applied == Enum.take(ordered, 2)
    assert is_binary(first.cursor)

    # The step stopped where it said it did: nothing after it is touched.
    for key <- Enum.drop(ordered, 2), key in keys do
      assert Org.get(ctx.db, key).identity_revision == revision
      assert Tightbeam.Wakes.list_for_session(ctx.db, key) == []
    end

    second =
      apply.(%{origin: "user:carla", params: %{all: true, limit: 200, cursor: first.cursor}})

    assert %{status: "complete", identity_revision: ^next, total: ^total, remaining: 0} = second
    assert second.cursor == nil
    assert second.target_session_keys == Enum.drop(ordered, 2)
    for key <- ordered, do: assert(Org.get(ctx.db, key).identity_revision == next)

    # A repeated run passes over current sessions and records nothing new.
    {:ok, [[wakes]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")
    again = apply.(%{origin: "user:carla", params: %{all: true, limit: 200}})

    assert %{status: "complete", total: ^total, remaining: 0, cursor: nil, applied: ^ordered} =
             again

    for result <- again.results do
      assert %{files: "already_current", stamp: "committed"} = result
      if result.session_key in keys, do: assert(result.prompt_enqueue == "already_pending")
    end

    assert {:ok, [[^wakes]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes")

    for params <- [
          %{all: true, limit: 0},
          %{all: true, limit: "2"},
          %{all: true, limit: 2, cursor: "not-a-cursor"}
        ] do
      assert %{code: "invalid"} = apply.(%{origin: "user:carla", params: params})
    end
  end

  # The wake scheduler re-resolves every due prompt in the org whenever any
  # recipient becomes ready. Hundreds of reread prompts falling due together
  # held up all other delivery, so a run spaces them, across its steps too.
  test "identity apply --all spaces the reread prompts it schedules", ctx do
    base_dir = role_test_base("identity-apply-spacing")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)
    keys = for n <- 1..3, do: identity_apply_step_session(ctx.db, "spacing-#{n}", revision)

    identity_edit!(
      base_dir,
      "agentic-engineering.coder",
      {:skill, "model-release-intake", false},
      "spaced guidance",
      "test"
    )

    ensure_global_registry()
    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]
    started = System.system_time(:millisecond)

    first = apply.(%{origin: "user:carla", params: %{all: true, limit: 2}})
    rest = apply.(%{origin: "user:carla", params: %{all: true, limit: 200, cursor: first.cursor}})
    finished = System.system_time(:millisecond)
    assert %{status: "complete", cursor: nil} = rest

    due =
      for key <- identity_apply_visiting_order(ctx.db), key in keys do
        assert {:ok, [[due_at]]} =
                 DB.query(ctx.db, "SELECT dueAt FROM wakes WHERE sessionKey=?1", [key])

        due_at
      end

    # The first falls due at once; each later one a second after the one before,
    # and the second step continues where the first stopped.
    assert [first_due, second_due, third_due] = due
    assert first_due in started..finished
    assert second_due - first_due >= 1_000
    assert third_due - second_due >= 1_000
    assert third_due <= finished + 2_000
  end

  # A step also ends on time, so one slow target cannot stretch a request.
  test "identity apply --all ends a step once its time budget is spent", ctx do
    base_dir = role_test_base("identity-apply-budget")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)
    for n <- 1..3, do: identity_apply_step_session(ctx.db, "budget-#{n}", revision)

    identity_edit!(
      base_dir,
      "agentic-engineering.coder",
      {:skill, "model-release-intake", false},
      "budgeted guidance",
      "test"
    )

    ensure_global_registry()

    apply =
      base_dir
      |> gateway_config(ctx.db, 0)
      |> Map.put(:identity_apply_step_budget_ms, 0)
      |> Gateway.handlers()
      |> Map.fetch!("identity-apply")

    ordered = identity_apply_visiting_order(ctx.db)
    step = apply.(%{origin: "user:carla", params: %{all: true, limit: 10}})

    # With no time left a step still makes progress, one session at a time.
    assert step.total == length(ordered)
    assert step.remaining == length(ordered) - 1
    assert step.target_session_keys == [hd(ordered)]
    assert is_binary(step.cursor)
  end

  test "identity apply reports a busy session and passes over it without waiting", ctx do
    base_dir = role_test_base("identity-apply-busy")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)
    busy = identity_apply_step_session(ctx.db, "busy-1", revision)
    free = identity_apply_step_session(ctx.db, "busy-2", revision)

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "busy pass guidance",
        "test"
      )

    ensure_global_registry()
    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    # A turn being set up holds this lock for as long as its adapter call takes.
    hold = fn key ->
      parent = self()

      holder =
        spawn_link(fn ->
          lock = {{Tightbeam.Gateway, :session_mutation, key}, self()}
          true = :global.set_lock(lock)
          send(parent, {:held, key})

          receive do
            :release -> :global.del_lock(lock)
          end

          send(parent, {:released, key})
        end)

      assert_receive {:held, ^key}
      holder
    end

    busy_holder = hold.(busy)
    pass = Task.async(fn -> apply.(%{origin: "user:carla", params: %{all: true}}) end)

    assert {:ok, result} = Task.yield(pass, 10_000) || Task.shutdown(pass, :brutal_kill)
    assert %{status: "partial", complete: false} = result
    assert free in result.applied
    refute busy in result.applied

    assert %{
             outcome: "busy",
             files: "not_started",
             stamp: "not_committed",
             prompt_enqueue: "not_attempted",
             reason: reason
           } = Enum.find(result.results, &(&1.session_key == busy))

    assert reason =~ "apply it again"
    assert Org.get(ctx.db, busy).identity_revision == revision
    assert Org.get(ctx.db, free).identity_revision == next
    assert Tightbeam.Wakes.list_for_session(ctx.db, busy) == []

    # A session that is already current needs no lock, so a busy one is passed
    # as current rather than reported busy.
    free_holder = hold.(free)

    assert %{outcome: "applied", files: "already_current"} =
             apply.(%{origin: "user:carla", params: %{session_key: free}}).results |> hd()

    send(free_holder, :release)
    assert_receive {:released, ^free}
    send(busy_holder, :release)
    assert_receive {:released, ^busy}

    # Once the session is free the same command picks it up.
    assert %{status: "complete", applied: [^busy]} =
             apply.(%{origin: "user:carla", params: %{session_key: busy}})

    assert Org.get(ctx.db, busy).identity_revision == next
  end

  test "identity apply --all marks the rest superseded when a revision is published mid-run",
       ctx do
    base_dir = role_test_base("identity-apply-superseded")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)
    [first, second] = for n <- 1..2, do: identity_apply_step_session(ctx.db, "sup-#{n}", revision)

    second_cwd =
      Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), Org.get(ctx.db, second))

    Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, second_cwd)
    second_skill = Path.join(second_cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")
    second_body = File.read!(second_skill)

    started =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "run revision",
        "test"
      )

    ensure_global_registry()
    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    assert [^first, ^second | _] = identity_apply_visiting_order(ctx.db)
    step = apply.(%{origin: "user:carla", params: %{all: true, limit: 1}})
    assert %{identity_revision: ^started, applied: [^first]} = step

    published =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "newer revision",
        "test"
      )

    rest = apply.(%{origin: "user:carla", params: %{all: true, limit: 200, cursor: step.cursor}})

    # The run keeps its own revision and says the remainder was overtaken.
    assert %{status: "partial", identity_revision: ^started, applied: [], cursor: nil} = rest

    assert [%{session_key: ^second} | _] = rest.results

    for result <- rest.results do
      assert %{
               outcome: "superseded",
               files: "not_started",
               stamp: "not_committed",
               prompt_enqueue: "not_attempted",
               current_identity_revision: ^published
             } = result
    end

    # Nothing of the overtaken revision reached the session: not its files,
    # not its stamp, not a prompt.
    assert File.read!(second_skill) == second_body
    assert Org.get(ctx.db, second).identity_revision == revision
    assert Tightbeam.Wakes.list_for_session(ctx.db, second) == []
  end

  # The archetype's composed guidance and skills cost one git process per
  # guidance file. A pass reads them once per archetype and harness.
  test "identity apply and status read an archetype snapshot once per pass", ctx do
    base_dir = role_test_base("identity-apply-snapshot-once")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)
    for n <- 1..3, do: identity_apply_step_session(ctx.db, "once-#{n}", revision)

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "read once guidance",
        "test"
      )

    ensure_global_registry()
    handlers = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))
    :erlang.trace_pattern({Identity, :snapshot_at!, 4}, true, [:local])
    on_exit(fn -> :erlang.trace_pattern({Identity, :snapshot_at!, 4}, false, [:local]) end)

    snapshot_reads = fn verb, params ->
      parent = self()

      worker =
        spawn_link(fn ->
          receive do
            :go ->
              send(parent, {:handled, handlers[verb].(%{origin: "user:carla", params: params})})
          end

          receive do
            :stop -> :ok
          end
        end)

      :erlang.trace(worker, true, [:call])
      send(worker, :go)
      assert_receive {:handled, result}, 30_000
      barrier = :erlang.trace_delivered(worker)
      assert_receive {:trace_delivered, ^worker, ^barrier}
      send(worker, :stop)

      reads =
        Stream.repeatedly(fn ->
          receive do
            {:trace, ^worker, :call,
             {Identity, :snapshot_at!, [_, read_revision, archetype, harness]}} ->
              {read_revision, archetype, harness}
          after
            0 -> nil
          end
        end)
        |> Enum.take_while(&(&1 != nil))

      {result, reads}
    end

    # Three coder sessions on one harness: one read, not three. No pair is
    # read twice.
    assert {%{status: "complete", applied: applied}, reads} =
             snapshot_reads.("identity-apply", %{all: true})

    assert length(applied) >= 3
    assert Enum.count(reads, &(&1 == {next, "agentic-engineering.coder", :codex})) == 1
    assert reads == Enum.uniq(reads)

    assert {%{sessions: sessions}, reads} = snapshot_reads.("identity-status", %{})
    assert length(sessions) >= 3
    assert Enum.count(reads, &(&1 == {next, "agentic-engineering.coder", :codex})) == 1
    assert reads == Enum.uniq(reads)
  end

  # The materializer can fail after touching an unknown subset of files. Report
  # the target and that uncertainty without claiming the stamp or prompt landed.
  test "a writer failure reports the target and leaves the prior stamp", ctx do
    base_dir = role_test_base("identity-apply-writer-fail")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    session =
      Org.create(ctx.db, %{
        session_key: "agent:identity-apply-writer-fail",
        display_name: "Identity apply writer fail",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        identity_name: "agentic-engineering.coder",
        identity_revision: revision,
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5.6-sol", effort: "medium")
      })

    Org.append_pointer(ctx.db, session.session_key, "thread-writer-fail", "created")
    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)

    # The injection: a regular file where the harness skill root has to be, so the
    # writer's own mkdir raises partway through the update.
    File.mkdir_p!(cwd)
    File.write!(Path.join(cwd, ".codex"), "not a directory")

    identity_edit!(
      base_dir,
      "agentic-engineering.coder",
      {:skill, "model-release-intake", false},
      "never lands",
      "test"
    )

    ensure_global_registry()

    {:ok, _ref, nil} =
      ConnRegistry.register(Tightbeam.ConnRegistry, %{
        pid: self(),
        user_id: "carla",
        device_id: "identity-apply-writer-fail-device",
        is_admin: false,
        subscriptions: MapSet.new(["chat"])
      })

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    result = apply.(%{origin: "user:carla", params: %{session_key: session.session_key}})

    assert %{
             status: "partial",
             complete: false,
             target_session_keys: [session_key],
             applied: [],
             results: [
               %{
                 outcome: "partial",
                 files: "partial_or_unknown",
                 stamp: "not_committed",
                 prompt_enqueue: "not_attempted",
                 prompt_delivery: "not_started",
                 reread: "unconfirmed",
                 reason: reason
               }
             ]
           } = result

    assert session_key == session.session_key
    assert is_binary(reason) and reason != ""

    assert Org.get(ctx.db, session.session_key).identity_revision == revision
    assert Ledger.pending_count(ctx.db, session.session_key) == 0
    refute_receive {:push, %{"type" => "stream_updated"}}, 200

    # No repair, either: what was in the way is still in the way.
    assert File.read!(Path.join(cwd, ".codex")) == "not a directory"
  end

  # Same-revision retries reuse the durable pending wake and do not rewrite a
  # complete projection or create another effective prompt.
  test "a same-revision retry reuses its pending prompt", ctx do
    base_dir = role_test_base("identity-apply-retry")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    session =
      Org.create(ctx.db, %{
        session_key: "agent:identity-apply-retry",
        display_name: "Identity apply retry",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        identity_name: "agentic-engineering.coder",
        identity_revision: revision,
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5.6-sol", effort: "medium")
      })

    Org.append_pointer(ctx.db, session.session_key, "thread-retry", "created")
    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
    Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, cwd)

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "retried served skill",
        "test"
      )

    ensure_global_registry()

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]
    call = %{origin: "user:carla", params: %{session_key: session.session_key}}

    assert %{
             applied: [session_key],
             identity_revision: ^next,
             results: [
               %{files: "materialized", prompt_enqueue: "recorded_pending", wake_id: wake_id}
             ]
           } = apply.(call)

    assert %{
             applied: [^session_key],
             identity_revision: ^next,
             results: [
               %{
                 files: "already_current",
                 prompt_enqueue: "already_pending",
                 prompt_delivery: "pending",
                 wake_id: ^wake_id
               }
             ]
           } = apply.(call)

    assert File.read!(Path.join(cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")) ==
             "retried served skill"

    assert Org.get(ctx.db, session.session_key).identity_revision == next

    assert [%{wake_id: ^wake_id, state: "pending"}] =
             Tightbeam.Wakes.list_for_session(ctx.db, session.session_key)

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey=?1", [
               session.session_key
             ])
  end

  for status <- ["failed", "failed_unknown"] do
    @tag failed_notice_status: status
    test "identity apply reuses its notice after #{status} delivery", ctx do
      base_dir = role_test_base("identity-apply-failed-notice")
      learn_engineering_identity!(base_dir)
      revision = Identity.live_revision!(base_dir)

      session =
        Org.create(ctx.db, %{
          session_key: "agent:identity-apply-failed-notice",
          display_name: "Identity apply retry",
          owner_user_id: "carla",
          origin: "user:carla",
          archetype: "agentic-engineering.coder",
          identity_name: "agentic-engineering.coder",
          identity_revision: revision,
          host: "testhost",
          harness: "codex",
          provider: "openai",
          model: Model.new("gpt-5.6-sol", effort: "medium")
        })

      Org.append_pointer(ctx.db, session.session_key, "thread-retry", "created")
      cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
      Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, cwd)

      next =
        identity_edit!(
          base_dir,
          "agentic-engineering.coder",
          {:skill, "model-release-intake", false},
          "retried served skill",
          "test"
        )

      ensure_global_registry()

      apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]
      call = %{origin: "user:carla", params: %{session_key: session.session_key}}

      assert %{identity_revision: ^next, results: [%{wake_id: wake_id}]} = apply.(call)
      opts = [conn_registry: ctx.registry, lane_manager: ctx.lane]
      at = System.system_time(:millisecond) + 1_000
      assert [carrier] = NoticeBatcher.recover(ctx.db, at, opts)
      assert {:ok, turn} = Ledger.claim_next(ctx.db, session.session_key, "failed-notice")
      assert turn.wake_id == carrier

      evidence = %{
        "disposition" => "not_dispatched",
        "reason" => "transport_capacity_exceeded",
        "requestBytes" => 2,
        "limitBytes" => 1
      }

      assert :ok =
               Ledger.finish(ctx.db, turn.seq, ctx.failed_notice_status, "delivery failed",
                 owner_lease: turn.owner_lease,
                 prewrite_evidence:
                   if(ctx.failed_notice_status == "failed", do: evidence, else: nil)
               )

      for _ <- 1..2 do
        assert %{results: [%{prompt_enqueue: "already_recorded", wake_id: ^wake_id}]} =
                 apply.(call)

        assert {:ok, [[1]]} =
                 DB.query(
                   ctx.db,
                   "SELECT COUNT(*) FROM wakes WHERE sessionKey=?1 AND consumer='prompt' AND digest=0 AND prompt=?2",
                   [session.session_key, Wakes.get(ctx.db, wake_id).prompt]
                 )
      end

      if ctx.failed_notice_status == "failed" do
        # A proven prewrite failure is retried by the existing restoration path,
        # rather than by applying the identity again. The successor is transport
        # lineage for the same notice, not a second identity-apply notice.
        assert {:ok, [retry_id]} =
                 DB.transaction(ctx.db, fn txn ->
                   Tightbeam.NoticeSubmission.restore_in_txn(txn, turn, evidence)
                 end)

        assert Tightbeam.NoticeAuthority.resolve!(ctx.db, retry_id).root_wake_id == wake_id

        assert [retry_carrier] =
                 NoticeBatcher.recover(ctx.db, Wakes.get(ctx.db, retry_id).due_at, opts)

        assert {:ok, retry_turn} =
                 Ledger.claim_next(ctx.db, session.session_key, "notice-recovered")

        assert retry_turn.wake_id == retry_carrier
        assert length(:binary.matches(retry_turn.prompt, "Re-read your Tightbeam skills")) == 1

        assert :ok =
                 Ledger.finish(ctx.db, retry_turn.seq, "delivered", nil,
                   owner_lease: retry_turn.owner_lease
                 )

        assert [] = NoticeBatcher.recover(ctx.db, at + 60_000, opts)
        assert %{results: [%{prompt_enqueue: "already_recorded"}]} = apply.(call)

        assert {:ok, [[2]]} =
                 DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey=?1", [
                   session.session_key
                 ])
      end
    end
  end

  # R-02: a retired session is not a target. Retiring is a state flip, not a
  # delete, so the row is still readable — and being readable is not the same as
  # being writable. A retired key answers exactly as an unknown key does, because
  # apply has nothing to do for either.
  test "identity apply gives a retired session no file update and no nudge", ctx do
    base_dir = role_test_base("identity-apply-retired")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    session =
      Org.create(ctx.db, %{
        session_key: "agent:identity-apply-retired",
        display_name: "Identity apply retired",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        identity_name: "agentic-engineering.coder",
        identity_revision: revision,
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5.6-sol", effort: "medium")
      })

    Org.append_pointer(ctx.db, session.session_key, "thread-retired", "created")
    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
    Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, cwd)
    skill = Path.join(cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")
    old_body = File.read!(skill)

    identity_edit!(
      base_dir,
      "agentic-engineering.coder",
      {:skill, "model-release-intake", false},
      "not for the retired",
      "test"
    )

    Org.retire(ctx.db, session.session_key, "test:gateway", 1_000)

    ensure_global_registry()

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    assert %{code: "not_found"} =
             apply.(%{origin: "user:carla", params: %{session_key: session.session_key}})

    assert File.read!(skill) == old_body
    assert Org.get(ctx.db, session.session_key).identity_revision == revision
    assert Ledger.pending_count(ctx.db, session.session_key) == 0
  end

  # `--all` captures its set once. A target retiring during the pass is re-read
  # before its own materialization; this does not hold the lifecycle row against a
  # later retirement.
  test "identity apply --all skips a session that retires between capture and update",
       ctx do
    base_dir = role_test_base("identity-apply-mid-retire")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    make = fn key, order ->
      session =
        Org.create(ctx.db, %{
          session_key: key,
          display_name: key,
          owner_user_id: "carla",
          origin: "user:carla",
          archetype: "agentic-engineering.coder",
          identity_name: "agentic-engineering.coder",
          identity_revision: revision,
          order_index: order,
          host: "testhost",
          harness: "codex",
          provider: "openai",
          model: Model.new("gpt-5.6-sol", effort: "medium")
        })

      Org.append_pointer(ctx.db, key, "thread-#{order}", "created")
      cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
      Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, cwd)
      {session, Path.join(cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")}
    end

    # `--all` orders by orderIndex, so first is updated before second.
    {first, _first_skill} = make.("agent:apply-mid-first", 1)
    {second, second_skill} = make.("agent:apply-mid-second", 2)
    old_second = File.read!(second_skill)

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "mid-pass guidance",
        "test"
      )

    # The injection: the second session retires exactly while the first is being
    # stamped — inside the window between the capture and the second's own update.
    :ok =
      DB.execute(ctx.db, """
      CREATE TRIGGER identity_apply_retire_mid_pass
      AFTER UPDATE OF identityRevision ON sessions
      WHEN NEW.sessionKey = '#{first.session_key}'
      BEGIN
        UPDATE sessions SET state = 'retired' WHERE sessionKey = '#{second.session_key}';
      END;
      """)

    ensure_global_registry()

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    assert %{applied: applied, identity_revision: ^next} =
             apply.(%{origin: "user:carla", params: %{all: true}})

    assert first.session_key in applied
    refute second.session_key in applied

    # The one that retired got nothing: no file update, no stamp, no nudge. The
    # pass is not refused for it either — the other sessions are still served.
    assert File.read!(second_skill) == old_second
    assert Org.get(ctx.db, second.session_key).identity_revision == revision
    assert Ledger.pending_count(ctx.db, second.session_key) == 0
    assert Org.get(ctx.db, first.session_key).identity_revision == next
  end

  # A run that started on one revision never stamps it once a newer one is
  # live. Files are written outside the org-wide lock, so the last check sits
  # between the file write and the stamp; a run whose revision is overtaken
  # before it reaches a session writes nothing there (see the stepped test).
  test "identity apply does not stamp a captured revision after a newer revision publishes",
       ctx do
    base_dir = role_test_base("identity-apply-newer-revision")
    learn_engineering_identity!(base_dir)
    original = Identity.live_revision!(base_dir)

    session =
      Org.create(ctx.db, %{
        session_key: "agent:identity-apply-newer-revision",
        display_name: "Identity apply newer revision",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        identity_name: "agentic-engineering.coder",
        identity_revision: original,
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5.6-sol", effort: "medium")
      })

    Org.append_pointer(ctx.db, session.session_key, "thread-newer-revision", "created")
    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
    Identity.provision_at!(base_dir, original, "agentic-engineering.coder", :codex, cwd)
    skill = Path.join(cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")

    captured =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "captured revision",
        "test"
      )

    ensure_global_registry()
    parent = self()

    # The injection: a newer revision is published after this session's files
    # are written and before its stamp.
    publish_newer = fn ->
      send(
        parent,
        {:newer,
         identity_edit!(
           base_dir,
           "agentic-engineering.coder",
           {:skill, "model-release-intake", false},
           "newer published revision",
           "test"
         )}
      )
    end

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    racing_apply =
      base_dir
      |> gateway_config(ctx.db, 0)
      |> Map.put(:on_identity_apply_files, publish_newer)
      |> Gateway.handlers()
      |> Map.fetch!("identity-apply")

    result = racing_apply.(%{origin: "user:carla", params: %{session_key: session.session_key}})
    assert_received {:newer, newer}

    assert %{
             status: "partial",
             complete: false,
             identity_revision: ^captured,
             target_session_keys: [session_key],
             applied: [],
             results: [
               %{
                 outcome: "superseded",
                 files: "materialized",
                 stamp: "not_committed",
                 prompt_enqueue: "not_attempted",
                 current_identity_revision: ^newer
               }
             ]
           } = result

    assert session_key == session.session_key
    assert Identity.live_revision!(base_dir) == newer

    # The files of the run's revision were already written when the newer one
    # was published; the stamp still names the revision before the run, so the
    # session reads as behind and the next apply rewrites the files.
    assert File.read!(skill) == "captured revision"
    assert Org.get(ctx.db, session.session_key).identity_revision == original
    assert Tightbeam.Wakes.list_for_session(ctx.db, session.session_key) == []

    assert %{
             status: "complete",
             identity_revision: ^newer,
             results: [
               %{outcome: "applied", files: "materialized", prompt_enqueue: "recorded_pending"}
             ]
           } = apply.(%{origin: "user:carla", params: %{session_key: session.session_key}})

    assert File.read!(skill) == "newer published revision"
    assert Org.get(ctx.db, session.session_key).identity_revision == newer
    assert [%{state: "pending"}] = Tightbeam.Wakes.list_for_session(ctx.db, session.session_key)
  end

  # A writer that fails BETWEEN two skill files leaves a partial file set. The
  # per-target result must preserve the observed partial write without stamping it.
  @tag pr230_behavior_repair: true
  test "a failure between two skill writes leaves the partial file set and no stamp", ctx do
    base_dir = role_test_base("identity-apply-partial")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    session =
      Org.create(ctx.db, %{
        session_key: "agent:identity-apply-partial",
        display_name: "Identity apply partial",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        identity_name: "agentic-engineering.coder",
        identity_revision: revision,
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5.6-sol", effort: "medium")
      })

    Org.append_pointer(ctx.db, session.session_key, "thread-partial", "created")
    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
    Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, cwd)

    skills = Path.join(cwd, ".codex/skills")
    alpha = Path.join(skills, "tightbeam__human-communication/SKILL.md")
    beta_dir = Path.join(skills, "tightbeam__model-release-intake")
    beta = Path.join(beta_dir, "SKILL.md")
    old_beta = File.read!(beta)

    identity_edit!(
      base_dir,
      "agentic-engineering.coder",
      {:skill, "human-communication", false},
      "alpha next",
      "test"
    )

    identity_edit!(
      base_dir,
      "agentic-engineering.coder",
      {:skill, "model-release-intake", false},
      "beta next",
      "test"
    )

    # The injection: the writer rewrites the elected skills in name order, so a
    # directory it cannot replace stops it PARTWAY — alpha rewritten, beta not.
    File.chmod!(beta_dir, 0o500)
    on_exit(fn -> File.chmod(beta_dir, 0o700) end)

    ensure_global_registry()

    {:ok, _ref, nil} =
      ConnRegistry.register(Tightbeam.ConnRegistry, %{
        pid: self(),
        user_id: "carla",
        device_id: "identity-apply-partial-device",
        is_admin: false,
        subscriptions: MapSet.new(["chat"])
      })

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    result = apply.(%{origin: "user:carla", params: %{session_key: session.session_key}})

    assert %{
             status: "partial",
             complete: false,
             target_session_keys: [session_key],
             results: [
               %{
                 outcome: "partial",
                 files: "partial_or_unknown",
                 stamp: "not_committed",
                 prompt_enqueue: "not_attempted",
                 prompt_delivery: "not_started"
               }
             ]
           } = result

    assert session_key == session.session_key

    # Partial, and left partial: the file that landed is the new one, the file
    # that did not is untouched, and the stamp still names the prior revision.
    assert File.read!(alpha) == "alpha next"
    assert File.read!(beta) == old_beta
    assert Org.get(ctx.db, session.session_key).identity_revision == revision
    assert Ledger.pending_count(ctx.db, session.session_key) == 0
    refute_receive {:push, %{"type" => "stream_updated"}}, 200
  end

  # Stamp and prompt record commit together. A stamp failure leaves files visible
  # but does not claim either durable session state or accepted notification.
  test "a stamp failure leaves the files but atomically withholds the prompt", ctx do
    base_dir = role_test_base("identity-apply-stamp-fail")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    session =
      Org.create(ctx.db, %{
        session_key: "agent:identity-apply-stamp-fail",
        display_name: "Identity apply stamp fail",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        identity_name: "agentic-engineering.coder",
        identity_revision: revision,
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5.6-sol", effort: "medium")
      })

    Org.append_pointer(ctx.db, session.session_key, "thread-stamp-fail", "created")
    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
    Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, cwd)
    skill = Path.join(cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "stamp-fail served skill",
        "test"
      )

    :ok =
      DB.execute(ctx.db, """
      CREATE TRIGGER identity_apply_stamp_failure
      BEFORE UPDATE OF identityRevision ON sessions
      BEGIN SELECT RAISE(ABORT, 'injected-stamp-failure'); END;
      """)

    ensure_global_registry()

    {:ok, _ref, nil} =
      ConnRegistry.register(Tightbeam.ConnRegistry, %{
        pid: self(),
        user_id: "carla",
        device_id: "identity-apply-stamp-fail-device",
        is_admin: false,
        subscriptions: MapSet.new(["chat"])
      })

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    result = apply.(%{origin: "user:carla", params: %{session_key: session.session_key}})

    assert %{
             status: "partial",
             target_session_keys: [session_key],
             results: [
               %{
                 outcome: "partial",
                 files: "materialized",
                 stamp: "not_committed",
                 prompt_enqueue: "persistence_failed",
                 prompt_delivery: "not_started"
               }
             ]
           } = result

    assert session_key == session.session_key

    assert File.read!(skill) == "stamp-fail served skill"
    assert Org.get(ctx.db, session.session_key).identity_revision == revision
    assert Ledger.pending_count(ctx.db, session.session_key) == 0
    refute_receive {:push, %{"type" => "stream_updated"}}, 200

    # The retry converges once the injected failure is gone: same files, and now
    # the stamp. No recovery protocol ran; the operator simply asked again.
    :ok = DB.execute(ctx.db, "DROP TRIGGER identity_apply_stamp_failure")

    assert %{status: "complete", applied: [_], identity_revision: ^next} =
             apply.(%{origin: "user:carla", params: %{session_key: session.session_key}})

    assert Org.get(ctx.db, session.session_key).identity_revision == next
    assert [%{state: "pending"}] = Tightbeam.Wakes.list_for_session(ctx.db, session.session_key)
  end

  # A failed durable enqueue rolls the stamp back with it; otherwise a same-revision
  # retry could wrongly believe the prompt had been recorded.
  test "a prompt persistence failure reports files without adopting the revision",
       ctx do
    base_dir = role_test_base("identity-apply-nudge-fail")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    session =
      Org.create(ctx.db, %{
        session_key: "agent:identity-apply-nudge-fail",
        display_name: "Identity apply nudge fail",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        identity_name: "agentic-engineering.coder",
        identity_revision: revision,
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5.6-sol", effort: "medium")
      })

    Org.append_pointer(ctx.db, session.session_key, "thread-nudge-fail", "created")
    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
    Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, cwd)
    skill = Path.join(cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "nudge-fail served skill",
        "test"
      )

    :ok =
      DB.execute(ctx.db, """
      CREATE TRIGGER identity_apply_nudge_failure
      BEFORE INSERT ON wakes
      WHEN NEW.sessionKey = '#{session.session_key}'
        AND NEW.origin = 'process:tightbeam'
        AND NEW.consumer = 'prompt'
      BEGIN SELECT RAISE(ABORT, 'injected-nudge-failure'); END;
      """)

    ensure_global_registry()

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    result = apply.(%{origin: "user:carla", params: %{session_key: session.session_key}})

    assert %{
             status: "partial",
             target_session_keys: [session_key],
             results: [
               %{
                 outcome: "partial",
                 files: "materialized",
                 stamp: "not_committed",
                 prompt_enqueue: "persistence_failed",
                 prompt_delivery: "not_started",
                 reason: reason
               }
             ]
           } = result

    assert session_key == session.session_key
    assert reason =~ "injected-nudge-failure"

    # Files remain, while the transaction leaves the previous stamp and no wake.
    assert File.read!(skill) == "nudge-fail served skill"
    assert Org.get(ctx.db, session.session_key).identity_revision == revision
    assert Ledger.pending_count(ctx.db, session.session_key) == 0
    assert [] = Tightbeam.Wakes.list_for_session(ctx.db, session.session_key)

    :ok = DB.execute(ctx.db, "DROP TRIGGER identity_apply_nudge_failure")

    assert %{status: "complete", applied: [_], identity_revision: ^next} =
             apply.(%{origin: "user:carla", params: %{session_key: session.session_key}})

    assert Org.get(ctx.db, session.session_key).identity_revision == next
    assert [%{state: "pending"}] = Tightbeam.Wakes.list_for_session(ctx.db, session.session_key)
  end

  # A caller can lose the response after the transaction commits. A retry checks
  # the durable wake before writing another one, so restart/retry cannot duplicate it.
  test "a lost apply response retries the existing durable prompt", ctx do
    base_dir = role_test_base("identity-apply-lost-response")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    session =
      Org.create(ctx.db, %{
        session_key: "agent:identity-apply-lost-response",
        display_name: "Identity apply lost response",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        identity_name: "agentic-engineering.coder",
        identity_revision: revision,
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5.6-sol", effort: "medium")
      })

    Org.append_pointer(ctx.db, session.session_key, "thread-lost-response", "created")
    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
    Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, cwd)
    skill = Path.join(cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "lost-response served skill",
        "test"
      )

    ensure_global_registry()

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]
    call = %{origin: "user:carla", params: %{session_key: session.session_key}}

    # The call committed, but the caller did not receive its response.
    assert %{
             applied: [session_key],
             identity_revision: ^next,
             results: [%{prompt_enqueue: "recorded_pending", wake_id: wake_id}]
           } = apply.(call)

    assert session_key == session.session_key

    # The retry, issued because the caller cannot tell success from silence.
    assert %{
             applied: [^session_key],
             identity_revision: ^next,
             results: [
               %{
                 files: "already_current",
                 prompt_enqueue: "already_pending",
                 prompt_delivery: "pending",
                 reread: "unconfirmed",
                 wake_id: ^wake_id
               }
             ]
           } = apply.(call)

    assert File.read!(skill) == "lost-response served skill"
    assert Org.get(ctx.db, session.session_key).identity_revision == next

    assert [%{wake_id: ^wake_id, state: "pending", prompt: prompt}] =
             Tightbeam.Wakes.list_for_session(ctx.db, session.session_key)

    assert prompt =~ "Re-read your Tightbeam skills before you continue work."

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wakes WHERE sessionKey=?1 AND state='pending' AND consumer='prompt' AND prompt=?2",
               [session.session_key, prompt]
             )

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey=?1", [
               session.session_key
             ])
  end

  test "identity apply commits while the scheduler is delayed and recovers after restart", ctx do
    base_dir = role_test_base("identity-apply-scheduler-delay")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    session =
      Org.create(ctx.db, %{
        session_key: "agent:identity-apply-scheduler-delay",
        display_name: "Identity apply scheduler delay",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        identity_name: "agentic-engineering.coder",
        identity_revision: revision,
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5.6-sol", effort: "medium")
      })

    Org.append_pointer(ctx.db, session.session_key, "thread-scheduler-delay", "created")
    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
    Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, cwd)

    next =
      identity_edit!(
        base_dir,
        "agentic-engineering.coder",
        {:skill, "model-release-intake", false},
        "scheduler recovery skill",
        "test"
      )

    ensure_global_registry()

    deliver = fn wake ->
      Gateway.deliver_prompt(
        wake.session_key,
        wake.origin,
        wake.prompt,
        db: ctx.db,
        wake_id: wake.wake_id,
        sender: wake.origin,
        target_gate: if(wake.target_gate == 0, do: nil, else: wake),
        fire_wake_in_txn: wake.origin == "process:tightbeam",
        conn_registry: ctx.registry,
        lane_manager: ctx.lane
      )
    end

    {:ok, scheduler} =
      Tightbeam.Wakes.start_link(
        db: ctx.db,
        name: Tightbeam.WakeScheduler,
        tick_ms: 60_000,
        deliver: deliver
      )

    Process.unlink(scheduler)
    on_exit(fn -> if Process.alive?(scheduler), do: GenServer.stop(scheduler) end)
    :ok = :sys.suspend(scheduler)

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]
    call = %{origin: "user:carla", params: %{session_key: session.session_key}}
    task = Task.async(fn -> apply.(call) end)
    fast_result = Task.yield(task, 3_000)
    :ok = :sys.resume(scheduler)

    result =
      case fast_result do
        {:ok, result} -> result
        nil -> Task.await(task, 10_000)
        other -> flunk("identity apply task failed: #{inspect(other)}")
      end

    assert match?({:ok, _result}, fast_result),
           "identity apply waited for the suspended wake scheduler"

    assert %{
             status: "complete",
             identity_revision: ^next,
             results: [
               %{prompt_enqueue: "recorded_pending", prompt_delivery: "pending", wake_id: wake_id}
             ]
           } = result

    assert [%{wake_id: ^wake_id, state: "pending"}] =
             Tightbeam.Wakes.list_for_session(ctx.db, session.session_key)

    assert Org.get(ctx.db, session.session_key).identity_revision == next

    # Restart the scheduler against the same product database. Its ordinary due
    # scan delivers the accepted record; apply itself does not make the call.
    :ok = GenServer.stop(scheduler)

    {:ok, restarted} =
      Tightbeam.Wakes.start_link(
        db: ctx.db,
        name: Tightbeam.WakeScheduler,
        tick_ms: 60_000,
        deliver: deliver
      )

    Process.unlink(restarted)
    on_exit(fn -> if Process.alive?(restarted), do: GenServer.stop(restarted) end)
    assert :ok = Tightbeam.Wakes.fire_due(Tightbeam.WakeScheduler)
    assert_receive {:ensure_lane, key}
    assert key == session.session_key

    assert %{state: "fired"} = Tightbeam.Wakes.get(ctx.db, wake_id)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM turns WHERE sessionKey=?1 AND origin='process:tightbeam'",
               [
                 session.session_key
               ]
             )

    assert %{
             status: "complete",
             results: [
               %{
                 files: "already_current",
                 prompt_enqueue: "already_recorded",
                 prompt_delivery: "queued",
                 reread: "unconfirmed",
                 wake_id: ^wake_id
               }
             ]
           } = apply.(call)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM turns WHERE sessionKey=?1 AND origin='process:tightbeam'",
               [session.session_key]
             )
  end

  # The refusal is the existing privacy-preserving one, and it happens before any
  # effect: no file written, no prompt queued, no stamp moved.
  test "identity apply refuses an unauthorized principal with no effect at all", ctx do
    base_dir = role_test_base("identity-apply-forbidden")
    learn_engineering_identity!(base_dir)
    revision = Identity.live_revision!(base_dir)

    session =
      Org.create(ctx.db, %{
        session_key: "agent:identity-apply-forbidden",
        display_name: "Identity apply forbidden",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "agentic-engineering.coder",
        identity_name: "agentic-engineering.coder",
        identity_revision: revision,
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("gpt-5.6-sol", effort: "medium")
      })

    Org.append_pointer(ctx.db, session.session_key, "thread-forbidden", "created")
    cwd = Placement.holder_workdir(gateway_config(base_dir, ctx.db, 0), session)
    Identity.provision_at!(base_dir, revision, "agentic-engineering.coder", :codex, cwd)
    skill = Path.join(cwd, ".codex/skills/tightbeam__model-release-intake/SKILL.md")
    body = File.read!(skill)

    identity_edit!(
      base_dir,
      "agentic-engineering.coder",
      {:skill, "model-release-intake", false},
      "must not reach an outsider's apply",
      "test"
    )

    ensure_global_registry()

    apply = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["identity-apply"]

    assert %{code: "forbidden", message: "admin required"} =
             apply.(%{origin: "user:not-admin", params: %{session_key: session.session_key}})

    assert File.read!(skill) == body
    assert Org.get(ctx.db, session.session_key).identity_revision == revision
    assert Ledger.pending_count(ctx.db, session.session_key) == 0
  end

  # The cancel verb inherited GenServer.call's 5s default back when the lane only
  # ever did fast work. `at_turn_boundary/2` makes the lane occupiable for as long
  # as its caller needs, so that unchosen default was a deadline: a cancel issued
  # while the lane was occupied died of timeout instead of answering. Nothing was
  # running, so the true answer was :not_running all along — a timeout exit reads
  # as "something is broken" when the truth is "nothing was running".
  test "cancel waits for the boundary instead of timing out under it", ctx do
    session = create_session(ctx.db, "agent:lane-cancel-wait", "carla")
    start_lane!(ctx.db, session.session_key)
    assert [{lane_pid, _}] = Registry.lookup(Tightbeam.LaneRegistry, session.session_key)

    parent = self()

    occupier =
      Task.async(fn ->
        SessionLane.at_turn_boundary(session.session_key, fn ->
          send(parent, :boundary_entered)

          receive do
            :release -> :done
          end
        end)
      end)

    assert_receive :boundary_entered, 5_000

    # A cancel arrives while the lane is occupied.
    canceller =
      spawn(fn ->
        send(parent, {:cancel_result, SessionLane.cancel_current(session.session_key)})
      end)

    ref = Process.monitor(canceller)

    # The wait is the subject, not incidental: it must outlast the 5s default this
    # call used to inherit. Under that default the caller is already dead here.
    refute_receive {:DOWN, ^ref, :process, _, _}, 5_500
    refute_received {:cancel_result, _}

    send(lane_pid, :release)

    # The true answer, late rather than never: nothing was running.
    assert_receive {:cancel_result, :not_running}, 10_000
    assert {:ok, :done} = Task.await(occupier, 10_000)
  end

  @tag cold_gateway: true, gateway_credential_transition: true, tmp_dir: true
  test "credential transitions publish the captured provider-session set exactly once", ctx do
    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_credential_transition.exs",
      "guarded-gateway-credential-transition: ok"
    )
  end

  @tag cold_gateway: true, gateway_credential_runtime: true, tmp_dir: true
  test "provider onboarding verifies read-only without starting a runtime", ctx do
    Tightbeam.GuardRuntimeFixture.run!(
      ctx.tmp_dir,
      "live_base_gateway_credential_runtime.exs",
      "guarded-gateway-credential-runtime: ok"
    )
  end

  # Driven through real spawns rather than hand-built session maps: the point of
  # the assertion is that the classes the CREATION paths actually stamp are the
  # ones the wire can name, and a fabricated origin proves nothing about that.
  test "direct process spawn and retirement retain actor and explicit ownership", ctx do
    base_dir = role_test_base("process-lifecycle")
    Archetypes.load!(base_dir)
    ensure_global_registry()
    handlers = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))
    Rules.load!(base_dir, Map.keys(handlers))

    call = %{
      verb: "spawn",
      origin: "process:automation",
      principal: {:process, "automation"},
      session_key: nil,
      params: %{
        display_name: "Process worker",
        handle: "process-worker",
        owner_user_id: "carla",
        idempotency_key: "process-spawn"
      }
    }

    assert {:ok, created} = Dispatch.dispatch(ctx.db, handlers, call)
    session = Org.get(ctx.db, created.session_key)
    assert session.owner_user_id == "carla"
    assert session.origin == "process:automation"
    assert session.spawned_by == nil
    assert Roles.get(ctx.db, "process-worker").owner_user_id == "carla"
    assert {:ok, replayed} = Dispatch.dispatch(ctx.db, handlers, call)
    assert replayed.session_key == created.session_key

    retirement = %{
      call
      | verb: "retire",
        session_key: created.session_key,
        params: %{idempotency_key: "process-retire"}
    }

    assert {:ok, retired} = Dispatch.dispatch(ctx.db, handlers, retirement)
    assert created.session_key in retired.retired_session_keys
    assert Org.get(ctx.db, created.session_key).state == "retired"

    assert {:ok, events} =
             DB.query(
               ctx.db,
               "SELECT verb,principal,origin,payload FROM events WHERE verb IN ('spawn','retire') AND kind='verb'"
             )

    for verb <- ["spawn", "retire"] do
      assert Enum.any?(events, fn [v, principal, origin, payload] ->
               v == verb and principal == "process:automation" and origin == "process:automation" and
                 String.contains?(payload, created.session_key)
             end)
    end
  end

  test "startedBy names who started each session the spawn path can create", ctx do
    base_dir = role_test_base("started-by")
    Archetypes.load!(base_dir)
    ensure_global_registry()

    spawn = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["spawn"]

    typed =
      spawn.(%{
        origin: "user:carla",
        session_key: nil,
        params: %{display_name: "Typed", handle: "typed", idempotency_key: "sb-user"}
      })

    hired =
      spawn.(%{
        origin: "agent:typed",
        session_key: nil,
        params: %{display_name: "Hired", idempotency_key: "sb-agent"}
      })

    # The remedy class never comes off a transport — the rail remedy executor is
    # its only constructor — so it is admitted here by principal, as it is live.
    remedied =
      spawn.(%{
        origin: "remedy:review-before-merge",
        principal: {:remedy, %{action: "spawn", owner: "carla"}},
        session_key: nil,
        params: %{display_name: "Remedied", idempotency_key: "sb-remedy"}
      })

    for {result, origin, started_by} <- [
          {typed, "user:carla", "user"},
          {hired, "agent:typed", "agent"},
          {remedied, "remedy:review-before-merge", "substrate"}
        ] do
      stream = ctx.db |> Org.get(result.session_key) |> Payloads.stream_session()

      assert stream["startedBy"] == started_by, inspect(stream)
      assert stream["origin"] == origin, "origin stays as the detailed provenance"
    end
  end

  test "tune adopt writes the flag, unadopt clears it, and each pushes stream_updated", ctx do
    base_dir = role_test_base("adopt")
    Archetypes.load!(base_dir)
    ensure_global_registry()

    {:ok, _ref, nil} =
      ConnRegistry.register(Tightbeam.ConnRegistry, %{
        pid: self(),
        user_id: "carla",
        device_id: "adopt-device",
        is_admin: false,
        subscriptions: MapSet.new(["chat"])
      })

    tune = Gateway.handlers(gateway_config(base_dir, ctx.db, 0))["tune"]
    key = "k1"

    refute Org.get(ctx.db, key).adopted

    assert %{ok: true} =
             tune.(%{
               origin: "user:carla",
               session_key: key,
               params: %{setting: "adopt", adopted: true}
             })

    assert Org.get(ctx.db, key).adopted

    assert_receive {:push,
                    %{
                      "type" => "stream_updated",
                      "stream" => %{"sessionKey" => ^key, "adopted" => true}
                    }}

    assert %{ok: true} =
             tune.(%{
               origin: "user:carla",
               session_key: key,
               params: %{setting: "adopt", adopted: false}
             })

    refute Org.get(ctx.db, key).adopted

    assert_receive {:push,
                    %{
                      "type" => "stream_updated",
                      "stream" => %{"sessionKey" => ^key, "adopted" => false}
                    }}
  end

  # A temp copy of the packaged layout: the committed shim forwarding (per its
  # own DIR resolution) to a raw FAKE release probe that echoes the RELEASE_NODE
  # it was handed and the RAW inherited RELEASE_COOKIE — enough to prove the real
  # writer→consumer node seam and that the shim strips the cookie. The real
  # launcher's baked-cookie resolution is proven in release_cookie_resolution_test.
  defp faked_release_shim! do
    root = Path.join(System.tmp_dir!(), "tb-rel-#{System.unique_integer([:positive])}")
    bin = Path.join(root, "release/bin")
    rel_bin = Path.join(root, "release/release/bin")
    File.mkdir_p!(bin)
    File.mkdir_p!(rel_bin)

    shim = Path.join(bin, "tightbeam-gateway")
    File.cp!(@shim, shim)
    File.chmod!(shim, 0o755)

    fake = Path.join(rel_bin, "tightbeam_gateway")

    File.write!(
      fake,
      "#!/bin/sh\n" <>
        "printf 'REL_NODE=%s\\n' \"$RELEASE_NODE\"\n" <>
        "printf 'REL_COOKIE=%s\\n' \"${RELEASE_COOKIE-<unset>}\"\n" <>
        "for a in \"$@\"; do printf 'ARG=%s\\n' \"$a\"; done\n"
    )

    File.chmod!(fake, 0o755)
    on_exit(fn -> File.rm_rf!(root) end)
    shim
  end

  test "REST post carries submitter through the parser into history and the model prompt", ctx do
    ensure_global_registry()
    owner = ctx.device.user_id
    content = String.duplicate("hello é\n", 10_000)
    submitter = %{"identity" => nil, "displayName" => "Avery"}

    response =
      rest_post(ctx, "tbc_test", %{
        verb: "post",
        asUser: owner,
        sessionKey: "k1",
        params: %{
          clientMessageId: "c_rest_submitter",
          deviceId: "chat_submitter",
          content: content,
          attachments: [],
          submitter: submitter
        }
      })

    assert response.status == 200

    assert %{"result" => %{"ack" => "c_rest_submitter", "outcome" => "recorded"}} =
             JSON.decode!(response.resp_body)

    message_id = rest_post_message_id!(ctx.db, "k1", "chat_submitter", "c_rest_submitter")

    assert %{content: ^content, submitter: ^submitter, sender: "user:" <> ^owner} =
             Projection.get(ctx.db, message_id)

    assert %{"submitter" => ^submitter} =
             ctx.db |> StateResources.query_message(message_id) |> StateResources.message()

    prompt = "[from Avery]\n\n" <> content

    assert {:ok, [[^prompt]]} =
             DB.query(ctx.db, "SELECT prompt FROM turns WHERE messageId=?1", [message_id])
  end

  test "REST post records a canonical attachment with its existing identity", ctx do
    ensure_global_registry()
    owner = ctx.device.user_id

    asset =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "application/zip",
        "sample.zip",
        "original file bytes"
      )

    attachment = attachment_ref(asset, "sample.zip")

    body = %{
      verb: "post",
      asUser: owner,
      sessionKey: "k1",
      params: %{
        clientMessageId: "c_rest_attachment",
        deviceId: "chat_test",
        content: String.duplicate("open sample.zip\n", 8_000),
        attachments: [attachment]
      }
    }

    response = rest_post(ctx, "tbc_test", body)
    assert response.status == 200

    assert %{
             "result" => %{
               "ack" => "c_rest_attachment",
               "outcome" => "recorded",
               "sessionKey" => "k1",
               "deviceId" => "chat_test",
               "clientMessageId" => "c_rest_attachment",
               "messageId" => receipt_message_id,
               "turnSeq" => turn_seq
             }
           } = JSON.decode!(response.resp_body)

    assert is_integer(turn_seq)
    assert_receive {:ensure_lane, "k1"}

    message_id = rest_post_message_id!(ctx.db, "k1", "chat_test", "c_rest_attachment")
    assert receipt_message_id == message_id
    raw = Projection.get(ctx.db, message_id)
    assert raw.content == String.duplicate("open sample.zip\n", 8_000)
    assert raw.sender == "user:#{owner}"
    assert raw.attachments == [attachment]

    projected = StateResources.message(StateResources.query_message(ctx.db, message_id))

    assert projected["attachments"] == [
             Map.put(attachment, "delivery", %{"outcome" => "pending", "reason" => nil})
           ]
  end

  test "REST text post returns a stable recorded and duplicate receipt", ctx do
    ensure_global_registry()
    owner = ctx.device.user_id

    body = %{
      verb: "post",
      asUser: owner,
      sessionKey: "k1",
      params: %{
        clientMessageId: "c_rest_text_receipt",
        deviceId: "chat_test",
        content: "open the text prompt",
        attachments: []
      }
    }

    recorded = rest_post(ctx, "tbc_test", body)
    assert recorded.status == 200
    assert_receive {:ensure_lane, "k1"}

    assert %{
             "result" => %{
               "ack" => "c_rest_text_receipt",
               "outcome" => "recorded",
               "sessionKey" => "k1",
               "deviceId" => "chat_test",
               "clientMessageId" => "c_rest_text_receipt",
               "messageId" => message_id,
               "turnSeq" => turn_seq
             }
           } = JSON.decode!(recorded.resp_body)

    assert is_integer(turn_seq)

    duplicate = rest_post(ctx, "tbc_test", body)
    assert duplicate.status == 200

    assert %{
             "result" => %{
               "dedupe" => "duplicate",
               "outcome" => "duplicate",
               "sessionKey" => "k1",
               "deviceId" => "chat_test",
               "clientMessageId" => "c_rest_text_receipt",
               "messageId" => ^message_id,
               "turnSeq" => ^turn_seq
             }
           } = JSON.decode!(duplicate.resp_body)

    assert rest_post_message_id!(ctx.db, "k1", "chat_test", "c_rest_text_receipt") == message_id

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE clientMessageId=?1", [
               "c_rest_text_receipt"
             ])
  end

  test "REST post conflict returns a known refusal without a success receipt", ctx do
    ensure_global_registry()
    owner = ctx.device.user_id

    body = %{
      verb: "post",
      asUser: owner,
      sessionKey: "k1",
      params: %{
        clientMessageId: "c_rest_conflict_receipt",
        deviceId: "chat_test",
        content: "original text",
        attachments: []
      }
    }

    recorded = rest_post(ctx, "tbc_test", body)
    assert recorded.status == 200
    assert_receive {:ensure_lane, "k1"}

    conflict =
      rest_post(ctx, "tbc_test", put_in(body, [:params, :content], "different text"))

    assert conflict.status == 409

    assert JSON.decode!(conflict.resp_body) == %{
             "error" => %{"code" => "client_message_conflict"}
           }

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE clientMessageId=?1", [
               "c_rest_conflict_receipt"
             ])
  end

  test "REST skipped post result returns not-deliverable without a success receipt", ctx do
    owner = ctx.device.user_id

    response =
      rest_post_with_handlers(
        ctx,
        "tbc_test",
        %{
          verb: "post",
          asUser: owner,
          sessionKey: "k1",
          params: %{
            clientMessageId: "c_rest_skipped_receipt",
            deviceId: "chat_test",
            content: "known skipped post",
            attachments: []
          }
        },
        %{"post" => fn _call -> %{dedupe: "skipped"} end}
      )

    assert response.status == 409
    assert JSON.decode!(response.resp_body) == %{"error" => %{"code" => "not_deliverable"}}

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE clientMessageId=?1", [
               "c_rest_skipped_receipt"
             ])
  end

  @tag recipient_readiness: true
  test "REST post receipt leaves turnSeq null while the human post is queued", ctx do
    ensure_global_registry()
    owner = ctx.device.user_id

    {:appended, current_message} =
      Projection.append(ctx.db, %{
        session_key: "k1",
        role: "user",
        content: "current running work",
        sender: "session:k1"
      })

    {:ok, current_seq} =
      Tightbeam.Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: current_message.id,
        origin: "session:k1",
        prompt: "current running work"
      })

    assert {:ok, %{seq: ^current_seq}} =
             Tightbeam.Ledger.claim_next(ctx.db, "k1", "rest-post-receipt-test")

    response =
      rest_post(ctx, "tbc_test", %{
        verb: "post",
        asUser: owner,
        sessionKey: "k1",
        params: %{
          clientMessageId: "c_rest_queued_receipt",
          deviceId: "chat_test",
          content: "queue this text prompt",
          attachments: []
        }
      })

    assert response.status == 200

    assert %{
             "result" => %{
               "ack" => "c_rest_queued_receipt",
               "outcome" => "recorded",
               "sessionKey" => "k1",
               "deviceId" => "chat_test",
               "clientMessageId" => "c_rest_queued_receipt",
               "messageId" => message_id,
               "turnSeq" => nil
             }
           } = JSON.decode!(response.resp_body)

    assert rest_post_message_id!(ctx.db, "k1", "chat_test", "c_rest_queued_receipt") == message_id
  end

  test "shared post handler rechecks attachment size before accepting dispatch", ctx do
    owner = ctx.device.user_id

    asset =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "application/octet-stream",
        "oversized.bin",
        repeated_attachment_bytes(25_000_001)
      )

    config = gateway_config(ctx.catalog_base, ctx.db, 0)
    handlers = Gateway.handlers(config)

    result =
      Dispatch.dispatch(ctx.db, handlers, %{
        verb: "post",
        origin: "user:#{owner}",
        principal: {:user, owner},
        session_key: "k1",
        params: %{
          content: "open oversized.bin",
          device_id: "chat_test",
          client_message_id: "c_socket_over_limit",
          attachments: [attachment_ref(asset, "oversized.bin")]
        }
      })

    assert {:error, %{code: "attachment_over_limit"}} = result

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE clientMessageId=?1", [
               "c_socket_over_limit"
             ])

    refute_receive {:ensure_lane, "k1"}
  end

  test "attachment assessment is ordered, selected-session scoped, and keeps uncertainty explicit",
       ctx do
    ensure_global_registry()
    owner = ctx.device.user_id

    {:ok, {_name, zip_bytes}} =
      :zip.create('sample.zip', [{'note.txt', "original bytes"}], [:memory])

    zip =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "application/zip",
        "sample.zip",
        zip_bytes
      )

    missing =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "application/octet-stream",
        "missing.bin",
        <<1, 2, 3>>
      )

    File.rm!(Tightbeam.Assets.file_path(ctx.catalog_base, missing.asset_id))

    changed =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "application/octet-stream",
        "changed.bin",
        <<1, 2, 3>>
      )

    File.write!(Tightbeam.Assets.file_path(ctx.catalog_base, changed.asset_id), <<1, 2>>)

    oversized_bytes = repeated_attachment_bytes(25_000_001)

    oversized =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "application/octet-stream",
        "oversized.bin",
        oversized_bytes
      )

    assessment =
      rest_post(ctx, "tbc_test", %{
        verb: "assess_attachments",
        asUser: owner,
        sessionKey: "k1",
        params: %{
          clientMessageId: "c_assess_ordered",
          assetIds: [zip.asset_id, changed.asset_id, missing.asset_id, oversized.asset_id]
        }
      })

    assert assessment.status == 200

    assert %{
             "result" => %{
               "sessionKey" => "k1",
               "clientMessageId" => "c_assess_ordered",
               "maxDeliverableAttachmentBytes" => 25_000_000,
               "attachments" => [
                 %{"assetId" => zip_id, "assessment" => "will-deliver", "reason" => nil},
                 %{
                   "assetId" => changed_id,
                   "assessment" => "unknown",
                   "reason" => %{"code" => "assessment-unavailable"}
                 },
                 %{
                   "assetId" => missing_id,
                   "assessment" => "will-not-deliver",
                   "reason" => %{"code" => "attachment-unavailable"}
                 },
                 %{
                   "assetId" => oversized_id,
                   "assessment" => "will-not-deliver",
                   "reason" => %{"code" => "over-limit"}
                 }
               ]
             }
           } = JSON.decode!(assessment.resp_body)

    assert [zip.asset_id, changed.asset_id, missing.asset_id, oversized.asset_id] ==
             [zip_id, changed_id, missing_id, oversized_id]

    atomic_preflight =
      rest_post(ctx, "tbc_test", %{
        verb: "assess_attachments",
        asUser: owner,
        sessionKey: "k1",
        params: %{
          clientMessageId: "c_atomic_over_limit",
          assetIds: [zip.asset_id, oversized.asset_id]
        }
      })

    assert atomic_preflight.status == 200

    assert %{
             "result" => %{
               "clientMessageId" => "c_atomic_over_limit",
               "attachments" => [
                 %{"assetId" => ^zip_id, "assessment" => "will-deliver"},
                 %{"assetId" => ^oversized_id, "assessment" => "will-not-deliver"}
               ]
             }
           } = JSON.decode!(atomic_preflight.resp_body)

    Org.create(ctx.db, %{
      session_key: "k2",
      display_name: "alternate destination",
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: "default",
      host: "testhost",
      harness: "pi",
      provider: "opencode_go",
      model: Model.new("test-model")
    })

    selected_other_session =
      rest_post(ctx, "tbc_test", %{
        verb: "assess_attachments",
        asUser: owner,
        sessionKey: "k2",
        params: %{clientMessageId: "c_assess_other_session", assetIds: [zip.asset_id]}
      })

    assert selected_other_session.status == 200

    assert %{
             "result" => %{
               "sessionKey" => "k2",
               "attachments" => [
                 %{
                   "assetId" => ^zip_id,
                   "assessment" => "will-deliver",
                   "reason" => nil
                 }
               ]
             }
           } = JSON.decode!(selected_other_session.resp_body)

    unavailable =
      rest_post_with_handlers(
        ctx,
        "tbc_test",
        %{
          verb: "assess_attachments",
          asUser: owner,
          sessionKey: "k1",
          params: %{
            clientMessageId: "c_assess_application_failure",
            assetIds: [zip.asset_id, missing.asset_id]
          }
        },
        %{
          "assess_attachments" => fn _call ->
            %{code: "assessment-unavailable", message: "internal failure detail"}
          end
        }
      )

    assert unavailable.status == 503

    assert JSON.decode!(unavailable.resp_body) == %{
             "error" => %{
               "code" => "assessment-unavailable",
               "message" => "Attachment delivery could not be confirmed."
             },
             "sessionKey" => "k1",
             "clientMessageId" => "c_assess_application_failure",
             "maxDeliverableAttachmentBytes" => 25_000_000,
             "attachments" => [
               %{
                 "assetId" => zip.asset_id,
                 "assessment" => "unknown",
                 "reason" => %{
                   "code" => "assessment-unavailable",
                   "message" => "Attachment delivery could not be confirmed."
                 }
               },
               %{
                 "assetId" => missing.asset_id,
                 "assessment" => "unknown",
                 "reason" => %{
                   "code" => "assessment-unavailable",
                   "message" => "Attachment delivery could not be confirmed."
                 }
               }
             ]
           }

    unknown_asset =
      rest_post(ctx, "tbc_test", %{
        verb: "assess_attachments",
        asUser: owner,
        sessionKey: "k1",
        params: %{clientMessageId: "c_assess_missing_id", assetIds: ["a_unknown"]}
      })

    assert unknown_asset.status == 400
    assert JSON.decode!(unknown_asset.resp_body)["error"]["code"] == "invalid_message"

    post = %{
      verb: "post",
      asUser: owner,
      sessionKey: "k1",
      params: %{
        clientMessageId: "c_atomic_over_limit",
        deviceId: "chat_test",
        content: "mixed attachment send",
        attachments: [
          attachment_ref(zip, "sample.zip"),
          attachment_ref(oversized, "oversized.bin")
        ]
      }
    }

    refused = rest_post(ctx, "tbc_test", post)
    assert refused.status == 413

    assert JSON.decode!(refused.resp_body) == %{
             "error" => %{
               "code" => "attachment_over_limit",
               "message" => "This file exceeds the delivery limit."
             },
             "sessionKey" => "k1",
             "clientMessageId" => "c_atomic_over_limit",
             "maxDeliverableAttachmentBytes" => 25_000_000,
             "offendingAssetIds" => [oversized.asset_id]
           }

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE clientMessageId=?1", [
               "c_atomic_over_limit"
             ])

    missing_post =
      rest_post(ctx, "tbc_test", %{
        verb: "post",
        asUser: owner,
        sessionKey: "k1",
        params: %{
          clientMessageId: "c_metadata_without_bytes",
          deviceId: "chat_test",
          content: "the metadata row remains valid",
          attachments: [attachment_ref(missing, "missing.bin")]
        }
      })

    assert missing_post.status == 200
    assert_receive {:ensure_lane, "k1"}

    missing_message_id =
      rest_post_message_id!(ctx.db, "k1", "chat_test", "c_metadata_without_bytes")

    missing_session = Org.get(ctx.db, "k1")

    missing_prompt =
      Gateway.prepare_turn_prompt_content(
        ctx.db,
        %{seq: -1, message_id: missing_message_id, prompt: ""},
        missing_session,
        gateway_config(ctx.catalog_base, ctx.db, 0)
      )

    assert missing_prompt.content =~ "stored attachment bytes could not be read"

    assert [%{outcome: "not-delivered", reason: %{code: "attachment-unavailable"}}] =
             missing_prompt.attempts

    :ok = Tightbeam.AttachmentDelivery.record_attempts(ctx.db, missing_prompt.attempts, :unknown)

    assert StateResources.message(StateResources.query_message(ctx.db, missing_message_id))[
             "attachments"
           ] ==
             [
               Map.put(attachment_ref(missing, "missing.bin"), "delivery", %{
                 "outcome" => "not-delivered",
                 "reason" => %{
                   "code" => "attachment-unavailable",
                   "message" => "The stored attachment bytes are unavailable."
                 }
               })
             ]

    looped =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "application/octet-stream",
        "looped.bin",
        <<4, 5, 6>>
      )

    looped_path = Tightbeam.Assets.file_path(ctx.catalog_base, looped.asset_id)
    File.rm!(looped_path)
    File.ln_s!(Path.basename(looped_path), looped_path)

    looped_post =
      rest_post(ctx, "tbc_test", %{
        verb: "post",
        asUser: owner,
        sessionKey: "k1",
        params: %{
          clientMessageId: "c_unreadable_stored_bytes",
          deviceId: "chat_test",
          content: "the stored bytes cannot be inspected",
          attachments: [attachment_ref(looped, "looped.bin")]
        }
      })

    assert looped_post.status == 200

    looped_message_id =
      rest_post_message_id!(ctx.db, "k1", "chat_test", "c_unreadable_stored_bytes")

    log =
      capture_log(fn ->
        looped_prompt =
          Gateway.prepare_turn_prompt_content(
            ctx.db,
            %{seq: -1, message_id: looped_message_id, prompt: ""},
            Org.get(ctx.db, "k1"),
            gateway_config(ctx.catalog_base, ctx.db, 0)
          )

        assert looped_prompt.content =~ "stored attachment bytes could not be read"
      end)

    assert log =~ "Attachment original file stat failed (eloop)"
    refute log =~ looped.asset_id
  end

  test "a failed workspace transfer replaces a favorable assessment with its persisted reason",
       ctx do
    ensure_global_registry()
    owner = ctx.device.user_id

    register_hosts(ctx.db, %{
      "remote-test" => %{ssh: "test@unreachable", base_dir: "/remote/tightbeam", cli_bin: nil}
    })

    session =
      Org.create(ctx.db, %{
        session_key: "k3",
        display_name: "remote destination",
        owner_user_id: owner,
        origin: "user:#{owner}",
        archetype: "default",
        host: "remote-test",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("test-model")
      })

    asset =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "application/octet-stream",
        "transfer.bin",
        "workspace transfer fixture"
      )

    assessment =
      rest_post(ctx, "tbc_test", %{
        verb: "assess_attachments",
        asUser: owner,
        sessionKey: "k3",
        params: %{clientMessageId: "c_remote_transfer_failure", assetIds: [asset.asset_id]}
      })

    assert assessment.status == 200

    assert %{
             "result" => %{
               "sessionKey" => "k3",
               "attachments" => [%{"assessment" => "will-deliver", "reason" => nil}]
             }
           } = JSON.decode!(assessment.resp_body)

    post =
      rest_post(ctx, "tbc_test", %{
        verb: "post",
        asUser: owner,
        sessionKey: "k3",
        params: %{
          clientMessageId: "c_remote_transfer_failure",
          deviceId: "chat_test",
          content: "open transfer.bin",
          attachments: [attachment_ref(asset, "transfer.bin")]
        }
      })

    assert post.status == 200
    assert_receive {:ensure_lane, "k3"}
    message_id = rest_post_message_id!(ctx.db, "k3", "chat_test", "c_remote_transfer_failure")

    config =
      gateway_config(ctx.catalog_base, ctx.db, 0)
      |> Map.put(:sh, fn _command -> {"fixture transfer failure", 255} end)

    prepared =
      Gateway.prepare_turn_prompt_content(
        ctx.db,
        %{seq: -1, message_id: message_id, prompt: ""},
        session,
        config
      )

    assert prepared.content =~ "could not be transferred"
    assert [%{outcome: "not-delivered", reason: %{code: "transfer-failed"}}] = prepared.attempts

    :ok = Tightbeam.AttachmentDelivery.record_attempts(ctx.db, prepared.attempts, :unknown)

    assert StateResources.message(StateResources.query_message(ctx.db, message_id))["attachments"] ==
             [
               Map.put(attachment_ref(asset, "transfer.bin"), "delivery", %{
                 "outcome" => "not-delivered",
                 "reason" => %{
                   "code" => "transfer-failed",
                   "message" => "This file could not be delivered to the agent."
                 }
               })
             ]
  end

  test "ephemeral turns receive originals in the temporary agent workspace", ctx do
    owner = ctx.device.user_id
    :ok = Tightbeam.Ephemeral.migrate(ctx.db)

    session =
      Org.create(ctx.db, %{
        session_key: "k4",
        display_name: "temporary destination",
        owner_user_id: owner,
        origin: "user:#{owner}",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("test-model")
      })

    {:ok, :ok} =
      DB.transaction(ctx.db, fn txn ->
        Tightbeam.Ephemeral.stamp_in_txn(txn, "k4", "k1")
        :ok
      end)

    bytes = "temporary workspace attachment"

    asset =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "application/octet-stream",
        "temporary.bin",
        bytes
      )

    {:appended, message} =
      Projection.append(ctx.db, %{
        session_key: "k4",
        role: "user",
        content: "open temporary.bin",
        client_message_id: "c_ephemeral_attachment",
        attachments: [attachment_ref(asset, "temporary.bin")]
      })

    config = gateway_config(ctx.catalog_base, ctx.db, 0)

    Placement.with_turn_directory(config, session, fn ->
      prepared =
        Gateway.prepare_turn_prompt_content(
          ctx.db,
          %{seq: -1, message_id: message.id, prompt: ""},
          session,
          config
        )

      path = original_attachment_path!(prepared.content)
      assert File.read!(path) == bytes
      assert path =~ "/.tightbeam/attachments/#{message.id}/"
      assert [%{outcome: "delivered"}] = prepared.attempts
      :ok
    end)
  end

  test "Antigravity sessions receive inline images and original files by default", ctx do
    owner = ctx.device.user_id
    :ok = Tightbeam.Ephemeral.migrate(ctx.db)

    session =
      Org.create(ctx.db, %{
        session_key: "k4",
        display_name: "antigravity destination",
        owner_user_id: owner,
        origin: "user:#{owner}",
        archetype: "default",
        host: "testhost",
        harness: "antigravity",
        provider: "google",
        model: Model.new("test-model")
      })

    {:ok, :ok} =
      DB.transaction(ctx.db, fn txn ->
        Tightbeam.Ephemeral.stamp_in_txn(txn, "k4", "k1")
        :ok
      end)

    png_bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3>>
    jpeg_bytes = <<255, 216, 255, 1, 2, 3, 4>>
    file_bytes = "webarchive-like original"

    put = fn mime, name, bytes ->
      Tightbeam.Assets.put(ctx.db, ctx.catalog_base, owner, mime, name, bytes)
    end

    png = put.("image/png", "shot.png", png_bytes)
    jpeg = put.("image/jpeg", "photo.jpg", jpeg_bytes)
    original = put.("application/octet-stream", "page.webarchive", file_bytes)

    {:appended, message} =
      Projection.append(ctx.db, %{
        session_key: "k4",
        role: "user",
        content: "look at these",
        client_message_id: "c_antigravity_attachments",
        attachments: [
          attachment_ref(png, "shot.png"),
          attachment_ref(jpeg, "photo.jpg"),
          attachment_ref(original, "page.webarchive")
        ]
      })

    config = gateway_config(ctx.catalog_base, ctx.db, 0)

    Placement.with_turn_directory(config, session, fn ->
      prepared =
        Gateway.prepare_turn_prompt_content(
          ctx.db,
          %{seq: -1, message_id: message.id, prompt: "look at these"},
          session,
          config
        )

      assert [
               %{type: "text"},
               %{type: "image", mimeType: "image/png", data: png_data},
               %{type: "text", text: jpeg_label},
               %{type: "image", mimeType: "image/jpeg", data: jpeg_data},
               %{type: "text", text: original_label}
             ] = prepared.content

      assert Base.decode64!(png_data) == png_bytes
      assert Base.decode64!(jpeg_data) == jpeg_bytes
      refute jpeg_label =~ "not enabled"
      refute original_label =~ "not enabled"

      path = original_attachment_path!(original_label)
      assert File.read!(path) == file_bytes
      assert path =~ "/.tightbeam/attachments/#{message.id}/"
      assert Enum.all?(prepared.attempts, &(&1.outcome == "delivered"))
      :ok
    end)
  end

  test "ZIP and both inclusive size boundaries reach the selected workspace byte-for-byte", ctx do
    ensure_global_registry()
    owner = ctx.device.user_id

    start_supervised!({Tightbeam.Firehose.Hub, name: Tightbeam.Firehose.Hub})

    :ok =
      Tightbeam.Firehose.Hub.register(Tightbeam.Firehose.Hub, self(), %{
        mode: :subscribed,
        db: ctx.db,
        user_id: owner,
        is_admin: false
      })

    :ok =
      Tightbeam.Firehose.Hub.subscribe(
        Tightbeam.Firehose.Hub,
        self(),
        "attachment-delivery-test",
        %{
          "classes" => ["message.attachment_delivery.updated"],
          "sessionKey" => "k1"
        }
      )

    {:ok, {_name, zip_bytes}} =
      :zip.create('sample.zip', [{'note.txt', "ZIP reaches the receiver"}], [:memory])

    zip =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "application/zip",
        "r\u00e9sum\u00e9 notes.zip",
        zip_bytes
      )

    near_bytes = repeated_attachment_bytes(24_999_999)

    near =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "application/octet-stream",
        "near.bin",
        near_bytes
      )

    limit_bytes = repeated_attachment_bytes(25_000_000)

    limit =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "application/octet-stream",
        "limit.bin",
        limit_bytes
      )

    for {client_message_id, asset, filename, expected_bytes} <- [
          {"c_zip_original", zip, "r\u00e9sum\u00e9 notes.zip", zip_bytes},
          {"c_near_limit", near, "near.bin", near_bytes},
          {"c_limit_inclusive", limit, "limit.bin", limit_bytes}
        ] do
      response =
        rest_post(ctx, "tbc_test", %{
          verb: "post",
          asUser: owner,
          sessionKey: "k1",
          params: %{
            clientMessageId: client_message_id,
            deviceId: "chat_test",
            content: "open #{filename}",
            attachments: [attachment_ref(asset, filename)]
          }
        })

      assert response.status == 200

      if client_message_id == "c_zip_original" do
        assert_receive {:ensure_lane, "k1"}
      end

      message_id = rest_post_message_id!(ctx.db, "k1", "chat_test", client_message_id)

      raw = Projection.get(ctx.db, message_id)
      assert raw.attachments == [attachment_ref(asset, filename)]

      pending = StateResources.message(StateResources.query_message(ctx.db, message_id))

      assert pending["attachments"] == [
               Map.put(attachment_ref(asset, filename), "delivery", %{
                 "outcome" => "pending",
                 "reason" => nil
               })
             ]

      prepared =
        Gateway.prepare_turn_prompt_content(
          ctx.db,
          %{seq: -1, message_id: message_id, prompt: ""},
          Org.get(ctx.db, "k1"),
          gateway_config(ctx.catalog_base, ctx.db, 0)
        )

      path = original_attachment_path!(prepared.content)
      assert Path.basename(path) == "1-#{filename}"
      delivered_bytes = File.read!(path)
      assert byte_size(delivered_bytes) == byte_size(expected_bytes)
      assert :crypto.hash(:sha256, delivered_bytes) == :crypto.hash(:sha256, expected_bytes)

      if filename == "r\u00e9sum\u00e9 notes.zip" do
        assert {:ok, [{'note.txt', "ZIP reaches the receiver"}]} =
                 :zip.extract(delivered_bytes, [:memory])
      end

      previous_version = pending["rowVersion"]
      :ok = Tightbeam.AttachmentDelivery.record_attempts(ctx.db, prepared.attempts, :accepted)

      delivered = StateResources.message(StateResources.query_message(ctx.db, message_id))
      assert delivered["rowVersion"] > previous_version

      assert delivered["attachments"] == [
               Map.put(attachment_ref(asset, filename), "delivery", %{
                 "outcome" => "delivered",
                 "reason" => nil
               })
             ]

      page = StateResources.query_messages_for_session_page(ctx.db, "k1", :latest, 100)
      page_message = Enum.find(page.rows, &(&1.id == message_id))
      assert StateResources.message(page_message)["attachments"] == delivered["attachments"]

      notice =
        receive_firehose_notice_matching!(Tightbeam.Firehose.Hub, fn notice ->
          notice["class"] == "message.attachment_delivery.updated" and
            notice["payload"]["messageId"] == message_id
        end)

      assert notice["op"] == "observe"
      assert notice["refs"] == %{"messageId" => message_id, "sessionKey" => "k1"}

      assert notice["payload"] == %{
               "messageId" => message_id,
               "sessionKey" => "k1",
               "clientMessageId" => client_message_id,
               "assetId" => asset.asset_id,
               "delivery" => %{"outcome" => "delivered", "reason" => nil}
             }

      :ok = Tightbeam.Firehose.Hub.delivered(Tightbeam.Firehose.Hub, self())
    end
  end

  test "the existing inline image path still sends the same bytes", ctx do
    ensure_global_registry()
    owner = ctx.device.user_id
    image_bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3, 4>>

    asset =
      Tightbeam.Assets.put(
        ctx.db,
        ctx.catalog_base,
        owner,
        "image/png",
        "diagram.png",
        image_bytes
      )

    response =
      rest_post(ctx, "tbc_test", %{
        verb: "post",
        asUser: owner,
        sessionKey: "k1",
        params: %{
          clientMessageId: "c_image_unchanged",
          deviceId: "chat_test",
          content: "inspect the image",
          attachments: [attachment_ref(asset, "diagram.png")]
        }
      })

    assert response.status == 200
    assert_receive {:ensure_lane, "k1"}
    message_id = rest_post_message_id!(ctx.db, "k1", "chat_test", "c_image_unchanged")

    prepared =
      Gateway.prepare_turn_prompt_content(
        ctx.db,
        %{seq: -1, message_id: message_id, prompt: ""},
        Org.get(ctx.db, "k1"),
        gateway_config(ctx.catalog_base, ctx.db, 0)
      )

    assert [
             %{type: "text", text: label},
             %{type: "image", mimeType: "image/png", data: encoded}
           ] = prepared.content

    assert label =~ "diagram.png"
    assert label =~ "included inline."
    assert Base.decode64!(encoded) == image_bytes

    :ok = Tightbeam.AttachmentDelivery.record_attempts(ctx.db, prepared.attempts, :accepted)

    assert StateResources.message(StateResources.query_message(ctx.db, message_id))["attachments"] ==
             [
               Map.put(attachment_ref(asset, "diagram.png"), "delivery", %{
                 "outcome" => "delivered",
                 "reason" => nil
               })
             ]
  end

  defp ensure_provider_account_schema!(db) do
    :ok = Tightbeam.ProviderAccounts.ensure_schema(db)
    :ok = Tightbeam.ProviderAccounts.ensure_home_schema(db)
    :ok = Tightbeam.ProviderAccounts.ensure_pointer_schema(db)
  end

  defp select_named_provider_account!(db, host, harness, provider, label, revision) do
    {:ok, account} =
      Tightbeam.ProviderAccounts.onboarding_target(db, host, provider, harness, "new", label)

    account_id = account["id"]

    assert {:ok, :ok} =
             Tightbeam.ProviderAccounts.mark_signed_in(db, account_id, %{
               "identityReason" => "not_exposed_by_provider"
             })

    assert {:ok, {:ok, _next_revision}} =
             Tightbeam.ProviderAccounts.use_account(db, account_id, revision)

    account_id
  end

  defp account_discovery_config(base_dir, db) do
    gateway_config(base_dir, db, 0)
    |> Map.put(:provider_accounts_enabled, true)
  end

  defp gateway_config(base_dir, db, port) do
    %{
      base_dir: base_dir,
      cwd: "/tmp",
      port: port,
      default_harness: :claude,
      default_model: Model.new("claude-fable-5"),
      max_live_sessions_per_user: 50,
      wake_tick_ms: 1_000,
      onboarding_lease_ms: 1_800_000,
      db: db,
      credential_status: fn _provider -> :onboarded end,
      credential_kind: fn _provider -> :subscription end,
      patch_adapter: fn _harness, _path -> :ok end
    }
  end

  defp rest_post(ctx, bearer, body), do: rest_post_with_handlers(ctx, bearer, body, %{})

  defp rest_post_with_handlers(ctx, bearer, body, handler_overrides) do
    config =
      gateway_config(ctx.catalog_base, ctx.db, 0)
      |> Map.put(:conn_registry, ctx.registry)
      |> Map.put(:lane_manager, ctx.lane)

    handlers = Gateway.handlers(config) |> Map.merge(handler_overrides)

    opts = [
      db: ctx.db,
      base_dir: ctx.catalog_base,
      handlers: handlers,
      cli_token: "tbc_test"
    ]

    Plug.Test.conn(:post, "/agent/dispatch", JSON.encode!(body))
    |> Plug.Conn.put_req_header("authorization", "Bearer #{bearer}")
    |> Plug.Conn.put_req_header(
      "x-tightbeam-cli-version",
      Tightbeam.CliCompatibility.required_version()
    )
    |> Tightbeam.Wire.Router.call(Tightbeam.Wire.Router.init(opts))
  end

  defp rest_post_message_id!(db, session_key, device_id, client_message_id) do
    case DB.query(
           db,
           "SELECT id FROM messages WHERE sessionKey=?1 AND deviceId=?2 AND clientMessageId=?3",
           [session_key, device_id, client_message_id]
         ) do
      {:ok, [[message_id]]} -> message_id
      other -> flunk("REST post message lookup failed: #{inspect(other)}")
    end
  end

  defp attachment_ref(asset, filename) do
    %{
      "assetId" => asset.asset_id,
      "mimeType" => asset.mime_type,
      "filename" => filename,
      "size" => asset.size
    }
  end

  defp repeated_attachment_bytes(size) do
    pattern = for byte <- 0..255, into: <<>>, do: <<byte>>
    copies = div(size, byte_size(pattern))
    remainder = rem(size, byte_size(pattern))
    :binary.copy(pattern, copies) <> binary_part(pattern, 0, remainder)
  end

  defp original_attachment_path!(content) when is_binary(content) do
    case Regex.run(~r/original file bytes are available at (.+)\./, content) do
      [_, path] -> path
      _ -> flunk("prompt did not identify an agent-readable original file path")
    end
  end

  # Exercise background cleanup explicitly after the retirement request returns.
  defp retirement_cleanup_handler(config) do
    config =
      config
      |> Map.put_new(:workspace_archive_reserve_bytes, 0)
      |> Map.put_new(:workspace_archive_reserve_percent, 0)

    handler = Gateway.handlers(config)["retire"]

    fn call ->
      result = handler.(call)

      reports =
        Enum.map(Enum.uniq(result.retired_session_keys ++ [call.session_key]), fn key ->
          Tightbeam.WorkspaceCleanup.process_session(config, config.db, key)
        end)

      Map.put(result, :workspace_cleanup, reports)
    end
  end

  defp remote_cleanup_fixture(db, suffix) do
    base_dir =
      Path.join(
        System.tmp_dir!(),
        "gateway_remote_cleanup_#{suffix}_#{System.unique_integer([:positive])}"
      )

    File.rm_rf!(base_dir)
    File.mkdir_p!(base_dir)
    on_exit(fn -> File.rm_rf!(base_dir) end)

    host_name = "retire_#{suffix}"
    ssh = "retire-#{suffix}"
    work_item_id = "wi_remote_cleanup_#{suffix}"

    {:ok, _host} =
      Placement.register_host(db, host_name, %{ssh: ssh, base_dir: base_dir})

    session = create_session(db, "remote-cleanup-#{suffix}", "carla")

    {:ok, _} =
      DB.query(db, "UPDATE sessions SET host=?2 WHERE sessionKey=?1", [
        session.session_key,
        host_name
      ])

    session = Org.get(db, session.session_key)

    {:ok, _} =
      DB.query(
        db,
        """
        INSERT INTO work_items (id, title, ownerUserId, createdByUser, createdAt)
        VALUES (?1, 'Remote cleanup', 'carla', 'carla', 1)
        """,
        [work_item_id]
      )

    workspace = Placement.workdir_path(%{base_dir: base_dir, db: db}, session)
    File.mkdir_p!(workspace)

    %{
      base_dir: base_dir,
      host_name: host_name,
      ssh: ssh,
      work_item_id: work_item_id,
      session: session,
      workspace: workspace
    }
  end

  defp remote_artifact(db, fixture, suffix, origin_path) do
    message_id = "msg_remote_cleanup_#{suffix}"

    {:ok, _} =
      DB.query(
        db,
        """
        INSERT INTO messages (id, sessionKey, role, content, timestamp, llmVisibleMessageId)
        VALUES (?1, ?2, 'assistant', 'artifact-record', 1, ?1)
        """,
        [message_id, fixture.session.session_key]
      )

    Artifacts.record(db, %{
      principal: {:session, fixture.session.session_key},
      session_key: fixture.session.session_key,
      artifact_base_dir: fixture.base_dir,
      recorded_message_id: message_id,
      params: %{
        kind: "data",
        title: "Remote cleanup #{suffix}",
        origin_path: origin_path,
        work_item_id: fixture.work_item_id
      }
    })
  end

  defp role_test_base(suffix, ready? \\ true) do
    base_dir =
      Path.join(
        System.tmp_dir!(),
        "gateway_roles_#{suffix}_#{System.unique_integer([:positive])}"
      )

    File.rm_rf!(base_dir)
    File.mkdir_p!(base_dir)

    # Adapters are infrastructure, not the readiness variable under test: spinup
    # checks the adapter BEFORE credentials, so a test asking for a credentials
    # denial needs the adapter present regardless. These used to be satisfied by a
    # sibling checkout that happened to exist on the developer's machine (#46).
    for {bin, module} <- [
          {"claude-agent-acp", Tightbeam.Harness.Claude},
          {"codex-acp", Tightbeam.Harness.Codex}
        ] do
      adapter = Path.join([base_dir, "adapters", "node_modules", ".bin", bin])

      manifest =
        Path.join([
          base_dir,
          "adapters",
          "node_modules",
          module.install_package(),
          "package.json"
        ])

      File.mkdir_p!(Path.dirname(manifest))
      File.write!(manifest, JSON.encode!(%{"version" => module.adapter_version()}))
      File.mkdir_p!(Path.dirname(adapter))
      File.write!(adapter, "#!/bin/sh\nexit 0\n")
      File.chmod!(adapter, 0o755)
    end

    if ready? do
      auth_dir = Tightbeam.Homes.home_path(base_dir, "testhost", :claude)
      File.mkdir_p!(auth_dir)

      File.write!(
        Path.join(auth_dir, ".credentials.json"),
        ~s({"claudeAiOauth":{"accessToken":"test-token"}})
      )
    end

    on_exit(fn ->
      File.rm_rf!(base_dir)
      :persistent_term.erase(Archetypes)
    end)

    base_dir
  end

  defp learn_engineering_identity!(base_dir) do
    learn_engineering_identity_without_apply_fixture_skills!(base_dir)

    receipt =
      Tightbeam.Identity.Provenance.receipts(base_dir)
      |> Enum.find(&(&1.name == "agentic-engineering"))

    manifest_relative = Enum.find(receipt.paths, &String.ends_with?(&1, "archetypes/coder.toml"))
    assert manifest_relative

    assert {:kungfu, "agentic-engineering"} =
             Tightbeam.Identity.Provenance.owner_for_path(base_dir, manifest_relative)

    manifest_path = Path.join([base_dir, "identity", manifest_relative])
    manifest = File.read!(manifest_path)

    skills_line =
      manifest
      |> String.split("\n")
      |> Enum.find(&String.starts_with?(&1, "skills = "))

    assert skills_line in [
             ~s(skills = ["repository-retirement"]),
             ~s(skills = ["repository-retirement", "landing"])
           ]

    inherited_skills =
      skills_line
      |> String.replace_prefix("skills = [", "")
      |> String.trim_trailing("]")

    fixture_manifest =
      String.replace(
        manifest,
        skills_line,
        ~s(skills = ["human-communication", "model-release-intake", #{inherited_skills}]),
        global: false
      )

    identity_edit!(base_dir, "agentic-engineering.coder", :manifest, fixture_manifest, "test")
    Archetypes.load!(base_dir)
  end

  defp learn_engineering_identity_without_apply_fixture_skills!(base_dir) do
    assert :initialized = Identity.init!(base_dir)
    assert {:ok, _revision} = identity_learn!(base_dir, "agentic-engineering", "test")
    Archetypes.load!(base_dir)
  end

  defp create_session(db, session_key, owner_user_id, spawned_by \\ nil) do
    Org.create(db, %{
      session_key: session_key,
      display_name: session_key,
      owner_user_id: owner_user_id,
      origin: "user:#{owner_user_id}",
      spawned_by: spawned_by,
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })
  end

  defp create_work_item(db, title) do
    WorkItems.__handle__(db, "work-item-create", %{
      verb: "work-item-create",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{title: title}
    })
  end

  # A REAL lane for a session, because identity apply now decides its boundary in
  # the lane's mailbox: a session without one cannot be applied to at all. The
  # default runner is inert — these lanes exist to own a boundary, not to work.
  defp start_lane!(db, session_key, runner \\ fn _turn -> {:ok, %{}} end, opts \\ []) do
    task_sup =
      start_supervised!(
        {Task.Supervisor, name: :"lane_tasks_#{System.unique_integer([:positive])}"}
      )

    start_supervised!(%{
      id: {:lane, session_key},
      start:
        {SessionLane, :start_link,
         [[session_key: session_key, db: db, task_sup: task_sup, runner: runner] ++ opts]}
    })
  end

  defp start_reserved_lane!(db, session_key) do
    task_sup =
      start_supervised!(
        {Task.Supervisor, name: :"reserved_lane_tasks_#{System.unique_integer([:positive])}"}
      )

    start_supervised!(%{
      id: {:lane, session_key},
      start:
        {SessionLane, :start_link,
         [
           [
             session_key: session_key,
             db: db,
             task_sup: task_sup,
             runner: fn _turn -> {:ok, %{}} end,
             settlement_reservation: make_ref()
           ]
         ]}
    })
  end

  defp queued_harness_switch_config!(ctx, suffix, candidate) do
    base_dir = role_test_base(suffix)
    Archetypes.load!(base_dir)

    local_host = Placement.local_host_name()
    codex_auth = Tightbeam.Homes.home_path(base_dir, local_host, :codex)
    File.mkdir_p!(codex_auth)
    File.write!(Path.join(codex_auth, "auth.json"), "test-token")

    Org.set_host(ctx.db, "k1", local_host)
    put_host_catalog(local_host, "codex", [])

    put_host_catalog_entry(local_host, "codex", %{
      family: "gpt-5.6-sol",
      efforts: ["medium"],
      provider: :openai
    })

    start_supervised!({CoordinatorStub, candidate})
    start_reserved_lane!(ctx.db, "k1")

    config =
      gateway_config(base_dir, ctx.db, 0)
      |> Map.put(:conn_registry, ctx.registry)
      |> Map.put(:lane_manager, ctx.lane)

    {config, local_host}
  end

  defp enqueue_gateway_prompt!(db, session_key, sender, prompt) do
    # Seed an already-materialized queue for the handoff fixture. Prompts
    # admitted through Gateway while that queue is busy must stay editable
    # source rows until recipient readiness.
    stamped = "[from #{sender}]\n\n#{prompt}"

    {:appended, message} =
      Projection.append(db, %{
        session_key: session_key,
        role: "user",
        sender: sender,
        content: stamped
      })

    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: session_key,
        message_id: message.id,
        origin: sender,
        prompt: stamped
      })

    {seq, message}
  end

  # A started coder session on the Codex harness, stamped at `revision`.
  defp identity_apply_step_session(db, suffix, revision) do
    key = "agent:apply-#{suffix}"

    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "agentic-engineering.coder",
      identity_name: "agentic-engineering.coder",
      identity_revision: revision,
      host: "testhost",
      harness: "codex",
      provider: "openai",
      model: Model.new("gpt-5.6-sol", effort: "medium")
    })

    Org.append_pointer(db, key, "thread-#{suffix}", "created")
    key
  end

  # The fixed order `--all` steps visit sessions in.
  defp identity_apply_visiting_order(db) do
    db
    |> Org.list_for_user("", true)
    |> Enum.sort_by(&[&1.archetype, &1.harness, &1.session_key])
    |> Enum.map(& &1.session_key)
  end

  defp ensure_global_registry do
    case ConnRegistry.start_link(name: Tightbeam.ConnRegistry) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end

  defp assert_process_mailbox(name, minimum, attempts \\ 100)

  defp assert_process_mailbox(name, minimum, attempts) when attempts > 0 do
    case Process.info(Process.whereis(name), :message_queue_len) do
      {:message_queue_len, count} when count >= minimum ->
        :ok

      _ ->
        Process.sleep(10)
        assert_process_mailbox(name, minimum, attempts - 1)
    end
  end

  defp assert_process_mailbox(name, minimum, 0),
    do: flunk("#{inspect(name)} mailbox did not reach #{minimum} queued message(s)")

  defp credential_probe(parent, registration, command) do
    send(parent, {:credential_command, registration, command})

    case Enum.take(command, -3) do
      ["test", operator, path] when operator in ["-d", "-x"] ->
        if path in [
             "/remote/tb/homes/credential-worker-registration",
             "/remote/new-tb/homes/credential-worker-registration"
           ] do
          {"", 0}
        else
          {"", 1}
        end

      _ ->
        {"", 1}
    end
  end

  defp collect_credential_commands(registration, commands) do
    receive do
      {:credential_command, ^registration, command} ->
        collect_credential_commands(registration, [command | commands])
    after
      0 -> Enum.reverse(commands)
    end
  end

  defp successful_readiness_probe(command) do
    script = Enum.join(command, " ")

    if String.contains?(script, "cat ") and
         String.contains?(script, "/@agentclientprotocol/claude-agent-acp/package.json") do
      {JSON.encode!(%{"version" => Tightbeam.Harness.Claude.adapter_version()}), 0}
    else
      {"", 0}
    end
  end

  defp move_test_base(db, suffix, remote_host \\ "worker") do
    base_dir =
      Path.join(System.tmp_dir!(), "gateway_move_#{suffix}_#{System.unique_integer([:positive])}")

    File.rm_rf!(base_dir)
    manifests = Path.join([base_dir, "identity", "archetypes"])
    File.mkdir_p!(manifests)

    File.write!(
      Path.join(manifests, "default.toml"),
      "name = \"default\"\nwhere = [\"testhost\", \"#{remote_host}\"]\n"
    )

    Archetypes.load!(base_dir)
    on_exit(fn -> :persistent_term.erase(Archetypes) end)

    register_hosts(db, %{
      remote_host => %{ssh: remote_host, base_dir: "/remote/tb", cli_bin: nil}
    })

    base_dir
  end

  defp placement_test_base(suffix, where) do
    base_dir =
      Path.join(
        System.tmp_dir!(),
        "gateway_placement_#{suffix}_#{System.unique_integer([:positive])}"
      )

    manifests = Path.join([base_dir, "identity", "archetypes"])
    File.mkdir_p!(manifests)

    hosts = Enum.map_join(where, ", ", &inspect/1)
    File.write!(Path.join(manifests, "default.toml"), "name = \"default\"\nwhere = [#{hosts}]\n")
    Archetypes.load!(base_dir)

    on_exit(fn ->
      File.rm_rf!(base_dir)
      :persistent_term.erase(Archetypes)
    end)

    base_dir
  end

  defp test_workdir(base_dir, session_key) do
    digest =
      :crypto.hash(:sha256, session_key)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    Path.join([base_dir, "work", digest])
  end

  # `SessionLane.init/1` ends `send(self(), :nudge)` and returns, so
  # `start_supervised!` hands back a lane that has NOT yet claimed its turn.
  # The nudge sits ahead of this call in the lane's own mailbox, so a reply
  # here proves the claim ran and the runner task was spawned — collapsing
  # four unbarriered hops (supervisor start, lane init, sqlite claim, task
  # spawn) that a bare assert_receive would otherwise be timing.
  #
  # It does NOT prove the runner has RUN: the runner body executes in the
  # task process, so the send we then wait for is still one scheduling hop
  # away. That last hop is why the assert_receive stays. Measured under a
  # 5-lane load (load average ~90): 0-106ms against the 1000ms default.
  defp barrier_lane_started(lane), do: :sys.get_state(lane)

  defp eventually(fun, attempts \\ 60)

  defp eventually(fun, attempts) do
    cond do
      fun.() ->
        true

      attempts <= 1 ->
        false

      true ->
        Process.sleep(25)
        eventually(fun, attempts - 1)
    end
  end

  defp collect_pushes(0, acc), do: Enum.reverse(acc)

  defp collect_pushes(n, acc) do
    receive do
      {:push, payload} -> collect_pushes(n - 1, [payload | acc])
      {:push_message, _key, _seq, payload} -> collect_pushes(n - 1, [payload | acc])
      {:ensure_lane, _key} -> collect_pushes(n, acc)
    after
      1_000 -> flunk("timed out collecting golden frames")
    end
  end

  defp frame_name(%{"type" => "message", "role" => role}), do: "message:#{role}"

  defp frame_name(%{
         "type" => "event",
         "event" => "prompt_turn_state",
         "payload" => %{"state" => state}
       }),
       do: "turn:#{state}"

  defp frame_name(%{"type" => "typing", "active" => active}), do: "typing:#{active}"

  defp frame_name(%{
         "type" => "event",
         "event" => "activity",
         "payload" => %{"isActive" => active}
       }),
       do: "activity:#{active}"

  defp frame_name(%{"type" => "ack"}), do: "ack"

  defp assert_message_notice_matches_rest!(db, notice) do
    item =
      db
      |> StateResources.query_message(notice["payload"]["id"])
      |> StateResources.message()

    assert notice["payload"] == item
    assert notice["refs"]["messageId"] == item["id"]
    assert notice["refs"]["sessionKey"] == item["sessionKey"]
    item_bytes = StateResources.encode_item("transcript messages", item)
    wire_notice = Tightbeam.Firehose.Publisher.encode_wire_notice(notice)
    assert String.contains?(wire_notice, "\"payload\":" <> item_bytes)
  end

  defp receive_firehose_notice_matching!(hub, predicate) do
    assert_receive {:firehose_notice, notice}, 1_000

    if predicate.(notice) do
      notice
    else
      :ok = Tightbeam.Firehose.Hub.delivered(hub, self())
      receive_firehose_notice_matching!(hub, predicate)
    end
  end

  defp put_skill!(base_dir, name, body) do
    Identity.init!(base_dir)
    identity_edit!(base_dir, "default", {:skill, name, false}, body, "test")
    Archetypes.load!(base_dir)
  end

  defp identity_edit!(base, archetype, target, content, author) do
    candidate = Identity.edit!(base, archetype, target, content, author)
    assert {:ok, revision} = Identity.publish_live!(base, candidate)
    revision
  end

  defp identity_learn!(base, name, author) do
    case Identity.learn!(base, name, author) do
      {:ok, candidate} ->
        assert {:ok, revision} = Identity.publish_live!(base, candidate)
        {:ok, revision}

      other ->
        other
    end
  end

  defp start_runtime_supervisor do
    start_supervised!(%{
      id: Tightbeam.RuntimeSupervisor,
      start:
        {Supervisor, :start_link,
         [[], [strategy: :one_for_one, name: Tightbeam.RuntimeSupervisor]]}
    })
  end

  @tag firehose_creation_wire: true
  test "ordinary spawn and fresh Main publish committed creation frames matching REST", ctx do
    alias Tightbeam.ClientE2E.WS
    alias Tightbeam.Firehose.Hub
    base = role_test_base("creation-wire")
    Archetypes.load!(base)
    start_supervised!({Hub, name: Hub})

    start_supervised!(%{
      id: :creation_wire_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    handlers = Gateway.handlers(gateway_config(base, ctx.db, 0))

    opts =
      Tightbeam.Wire.Router.init(
        db: ctx.db,
        handlers: handlers,
        base_dir: base,
        defaults: %{harness: :claude, provider: "anthropic", model: Model.new("claude-fable-5")}
      )

    server =
      start_supervised!(
        {Bandit,
         plug: {Tightbeam.Wire.Router, opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {:ok, observer} = WS.connect("127.0.0.1", port, "/ws/changes?protocolVersion=2")
    on_exit(fn -> WS.close(observer) end)

    :ok =
      WS.send_text(
        observer,
        JSON.encode!(%{
          type: "subscribe",
          protocolVersion: 2,
          subscriptionId: "creation",
          filters: %{classes: ["session.spawned"]}
        })
      )

    {:ok, {:text, ready}, observer} = WS.recv(observer, 5_000)
    assert JSON.decode!(ready)["type"] == "subscription_ready"

    call = %{
      verb: "spawn",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{display_name: "Created worker", idempotency_key: "creation-wire"}
    }

    assert {:ok, created} = Tightbeam.Dispatch.dispatch(ctx.db, handlers, call)
    observer = assert_creation_wire(observer, port, created.session_key)
    # Retrying an idempotent spawn returns the same row and emits no extra creation.
    assert {:ok, %{session_key: key}} = Tightbeam.Dispatch.dispatch(ctx.db, handlers, call)
    assert key == created.session_key

    main_key = Org.personal_session_key(ctx.device.user_id)
    assert Org.get(ctx.db, main_key) == nil
    {:ok, client} = WS.connect("127.0.0.1", port, "/ws")
    on_exit(fn -> WS.close(client) end)
    auth = JSON.encode!(%{type: "auth", token: ctx.device.token, deviceId: ctx.device.device_id})
    :ok = WS.send_text(client, auth)
    {:ok, {:text, auth_result}, _client} = WS.recv(client, 5_000)
    assert JSON.decode!(auth_result)["success"] == true
    observer = assert_creation_wire(observer, port, main_key)
    {:ok, returning} = WS.connect("127.0.0.1", port, "/ws")
    on_exit(fn -> WS.close(returning) end)
    :ok = WS.send_text(returning, auth)
    {:ok, {:text, auth_result}, _returning} = WS.recv(returning, 5_000)
    assert JSON.decode!(auth_result)["success"] == true
    :sys.get_state(Hub)
    assert {:error, :timeout, _} = WS.recv(observer, 200)

    # A creating transaction that rolls back must not leak a creation frame.
    assert {:error, _} =
             DB.transaction(ctx.db, fn txn ->
               Org.create_in_txn(txn, %{
                 session_key: "rolled-back-creation",
                 display_name: "Rollback",
                 owner_user_id: "carla",
                 origin: "user:carla",
                 archetype: "default",
                 host: "testhost",
                 harness: "claude",
                 provider: "anthropic",
                 model: Model.new("claude-fable-5")
               })

               raise "rollback creation"
             end)

    :sys.get_state(Hub)
    assert Org.get(ctx.db, "rolled-back-creation") == nil
    assert {:error, :timeout, _} = WS.recv(observer, 200)
  end

  defp assert_creation_wire(observer, port, key) do
    {:ok, {:text, bytes}, observer} = Tightbeam.ClientE2E.WS.recv(observer, 5_000)
    frame = JSON.decode!(bytes)
    assert frame["type"] == "change"
    assert frame["class"] == "session.spawned"
    assert frame["refs"]["sessionKey"] == key
    url = ~c"http://127.0.0.1:#{port}/api/sessions/#{URI.encode(key, &URI.char_unreserved?/1)}"

    assert {:ok, {{_, 200, _}, _, body}} =
             :httpc.request(:get, {url, []}, [], body_format: :binary)

    row = JSON.decode!(body)["item"]
    assert row["sessionKey"] == key
    assert is_integer(frame["payload"]["createdAt"])
    assert frame["payload"]["createdAt"] == row["createdAt"]

    IO.puts(
      "creation wire evidence: " <>
        JSON.encode!(%{
          sessionKey: key,
          frameCreatedAt: frame["payload"]["createdAt"],
          restCreatedAt: row["createdAt"]
        })
    )

    observer
  end

  test "review ineligible helper discovery leaves its queued turn and absent lane alone", ctx do
    owner = self()
    lane_sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    manager =
      start_supervised!(
        {LaneManager,
         name: :discovery_review_manager,
         db: ctx.db,
         lane_sup: lane_sup,
         task_sup: Tightbeam.TurnTaskSupervisor,
         interval: 3_600_000,
         runner: fn turn ->
           send(owner, {:review_helper_started, turn.seq})

           receive do
             :finish_review -> {:ok, %{}}
           after
             3_000 -> {:ok, %{}}
           end
         end}
      )

    caller = create_session(ctx.db, "discovery-parent", "discovery-test-user")

    helper =
      create_session(ctx.db, "discovery-helper", "discovery-test-user", caller.session_key)

    assert {:ok, _} =
             DB.transaction(
               ctx.db,
               &Tightbeam.Ephemeral.stamp_in_txn(&1, helper.session_key, caller.session_key)
             )

    adapter = start_supervised!({TuneAdapterStub, {self(), resident: true}})
    start_supervised!({CoordinatorStub, {adapter, self()}})

    {:appended, message} =
      Projection.append(ctx.db, %{
        session_key: helper.session_key,
        role: "user",
        content: "synthetic helper work"
      })

    {:ok, seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: helper.session_key,
        message_id: message.id,
        origin: "user:discovery-test-user",
        prompt: message.content
      })

    assert [] == Registry.lookup(Tightbeam.LaneRegistry, helper.session_key)
    assert {:ok, [["queued"]]} = DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])
    assert is_nil(Org.current_pointer(ctx.db, helper.session_key))

    config =
      gateway_config(ctx.catalog_base, ctx.db, 0)
      |> Map.put(:lane_manager, manager)

    assert %{status: "unavailable", ids: []} =
             Gateway.switchable_model_status(helper.session_key, ctx.db, config)

    refute_receive {:review_helper_started, ^seq}, 300
    assert [] == Registry.lookup(Tightbeam.LaneRegistry, helper.session_key)
    assert {:ok, [["queued"]]} = DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])
    assert is_nil(Org.current_pointer(ctx.db, helper.session_key))
  end
end
