defmodule Tightbeam.Acp.AdapterTest do
  use Tightbeam.TestCase, async: false
  import ExUnit.CaptureLog

  doctest Tightbeam.Acp.Adapter

  alias Tightbeam.Acp.Adapter
  alias Tightbeam.{Archetypes, DB, Devices, Identity, Ledger, Projection, TurnEvents}
  alias Tightbeam.Firehose.Hub
  alias Tightbeam.Harness.Antigravity
  alias Tightbeam.Model
  alias Tightbeam.ErrorDiagnostic

  setup do
    previous = Application.get_env(:tightbeam, :enabled_dormant_harnesses)
    Application.put_env(:tightbeam, :enabled_dormant_harnesses, [:cursor])

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:tightbeam, :enabled_dormant_harnesses)
      else
        Application.put_env(:tightbeam, :enabled_dormant_harnesses, previous)
      end
    end)

    :ok
  end

  defmodule SlowBootAdapter do
    use GenServer

    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)

    @impl true
    def init(parent) do
      {:ok, parent, {:continue, :boot}}
    end

    @impl true
    def handle_continue(:boot, parent) do
      send(parent, {:adapter_booting, self()})

      receive do
        :finish_boot -> {:noreply, parent}
      end
    end

    @impl true
    def handle_call({:knows_session?, "resident"}, _from, parent),
      do: {:reply, true, parent}
  end

  defmodule AdapterCallingWakeScheduler do
    use GenServer

    def start_link({adapter_slot, owner}) do
      GenServer.start_link(__MODULE__, {adapter_slot, owner}, name: Tightbeam.WakeScheduler)
    end

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:fire_matching, fact_id}, _from, {adapter_slot, owner} = state) do
      adapter = Agent.get(adapter_slot, & &1)
      resident? = Tightbeam.Acp.Adapter.knows_session?(adapter, "missing")
      send(owner, {:matching_fired, fact_id, resident?})
      {:reply, :ok, state}
    end

    @impl true
  end

  # The defect this refactor exists to fix, in one assertion. A vendor
  # identifier whose bracket is a CONTEXT WINDOW (`claude-fable-5[1m]`) must
  # reach the harness intact; before the seam knew the difference it parsed the
  # bracket as one of OUR reasoning levels, sent `claude-fable-5` as the model
  # and `1m` as the effort, and the 1M-context model was unreachable.
  test "a vendor context variant crosses the adapter seam without loss" do
    {adapter, capture_path} = start_adapter()

    fable_1m = Model.new("claude-fable-5", context: "1m", effort: "high")

    assert :ok = Adapter.apply_model(adapter, "sess-1", fable_1m)

    config = fn id ->
      capture_path
      |> captured_requests()
      |> Enum.filter(&(&1["method"] == "session/set_config_option" and &1["configId"] == id))
      |> Enum.map(& &1["value"])
    end

    assert config.("model") == ["claude-fable-5[1m]"]
    assert config.("effort") == ["high"]

    assert {:ok, %Model{family: "claude-fable-5", context: "1m", effort: "high"}} =
             Adapter.current_model(adapter, "sess-1")
  end

  test "session/new exposes Claude switchable variants before any model prompt" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "claude-switchable-variants")

    assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
    assert {:ok, offered} = Adapter.switchable_models(adapter, "sess-1")

    assert Enum.map(offered, &Model.to_ref/1) == [
             "claude-opus-5-5",
             "claude-fable-5[1m]"
           ]

    assert {:ok, ["claude-opus-5-5", "claude-fable-5[1m]"]} =
             Adapter.advertised_model_ids(adapter, "sess-1")

    assert {:error, :session_not_initialized} =
             Adapter.switchable_models(adapter, "unrelated-session")

    assert {:error, :session_not_initialized} =
             Adapter.advertised_model_ids(adapter, "unrelated-session")

    requests = captured_requests(capture_path)
    assert Enum.any?(requests, &(&1["method"] == "session/new"))
    refute Enum.any?(requests, &(&1["method"] == "session/prompt"))
  end

  test "session/new exposes Codex switchable variants before any model prompt" do
    {adapter, capture_path} =
      start_adapter(harness: :codex, fail_mode: "codex-switchable-variants")

    assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
    assert {:ok, offered} = Adapter.switchable_models(adapter, "sess-1")

    assert Enum.map(offered, &Model.to_ref/1) == ["gpt-5.6-sol", "gpt-5.6-terra"]

    assert {:ok, ["gpt-5.6-sol", "gpt-5.6-terra"]} =
             Adapter.advertised_model_ids(adapter, "sess-1")

    refute Enum.any?(captured_requests(capture_path), &(&1["method"] == "session/prompt"))
  end

  test "discovery preserves an exact opaque Codex ID without model-switch parsing" do
    {adapter, _capture_path} =
      start_adapter(harness: :codex, fail_mode: "review-codex-id")

    assert {:ok, sid} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
    assert {:ok, ["o3"]} = Adapter.advertised_model_ids(adapter, sid)
    assert {:error, :model_capability_unavailable} = Adapter.switchable_models(adapter, sid)
  end

  test "a complete opaque model notification clears withdrawn canonical choices" do
    {adapter, _capture_path} =
      start_adapter(harness: :codex, fail_mode: "codex-switchable-variants")

    assert {:ok, sid} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")

    assert {:ok, ["gpt-5.6-sol", "gpt-5.6-terra"]} =
             Adapter.advertised_model_ids(adapter, sid)

    assert {:ok, [_ | _]} = Adapter.switchable_models(adapter, sid)

    send(
      adapter,
      {:acp_notification, "session/update",
       %{
         "sessionId" => sid,
         "update" => %{
           "sessionUpdate" => "config_option_update",
           "configOptions" => [
             %{"id" => "model", "options" => [%{"value" => "o3"}]}
           ]
         }
       }}
    )

    assert {:ok, ["o3"]} = Adapter.advertised_model_ids(adapter, sid)
    assert {:error, :model_capability_unavailable} = Adapter.switchable_models(adapter, sid)
  end

  test "discovery does not infer a Claude model ID from descriptive prose" do
    {adapter, _capture_path} = start_adapter(harness: :claude, fail_mode: "review-label")

    assert {:ok, sid} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
    assert {:ok, ["smart"]} = Adapter.advertised_model_ids(adapter, sid)

    refute "claude-for-2" in (case Adapter.advertised_model_ids(adapter, sid) do
                                {:ok, ids} -> ids
                                _ -> []
                              end)
  end

  test "discovery keeps exact IDs from grouped Codex model options" do
    {adapter, capture_path} = start_adapter(harness: :codex, fail_mode: "review-grouped")

    assert {:ok, sid} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
    assert {:ok, ["o3", "gpt-fixture[1m]"]} = Adapter.advertised_model_ids(adapter, sid)
    refute Enum.any?(captured_requests(capture_path), &(&1["method"] == "session/prompt"))
  end

  test "advertised IDs follow complete set-config replies through the adapter worker" do
    {adapter, capture_path} = start_adapter(harness: :codex, fail_mode: "review-edited-options")

    assert {:ok, sid} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
    assert {:ok, ["gpt-new", "withdrawn"]} = Adapter.advertised_model_ids(adapter, sid)
    assert {:ok, canonical_before} = Adapter.switchable_models(adapter, sid)
    assert Enum.map(canonical_before, &Model.to_ref/1) == ["gpt-new"]

    assert :ok = Adapter.apply_model(adapter, sid, Model.new("gpt-new"))
    assert {:ok, []} = Adapter.advertised_model_ids(adapter, sid)
    assert {:ok, []} = Adapter.switchable_models(adapter, sid)

    assert Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/set_config_option" and
               request["configId"] == "model" and request["value"] == "gpt-new"
           end)

    refute Enum.any?(captured_requests(capture_path), &(&1["method"] == "session/prompt"))
  end

  for source <- [:reply, :notification] do
    @withdrawal_source source
    test "a complete grouped-empty #{@withdrawal_source} withdraws populated model choices" do
      {adapter, _capture_path} =
        start_adapter(harness: :codex, fail_mode: "review-grouped-withdraw")

      assert {:ok, sid} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
      assert {:ok, ["gpt-new"]} = Adapter.advertised_model_ids(adapter, sid)
      assert {:ok, [model]} = Adapter.switchable_models(adapter, sid)
      assert Model.to_ref(model) == "gpt-new"

      case @withdrawal_source do
        :reply ->
          assert :ok = Adapter.apply_model(adapter, sid, Model.new("gpt-new"))

        :notification ->
          send(
            adapter,
            {:acp_notification, "session/update",
             %{
               "sessionId" => sid,
               "update" => %{
                 "sessionUpdate" => "config_option_update",
                 "configOptions" => [
                   %{"id" => "model", "options" => [%{"group" => "models", "options" => []}]}
                 ]
               }
             }}
          )
      end

      assert {:ok, []} = Adapter.advertised_model_ids(adapter, sid)
      assert {:ok, []} = Adapter.switchable_models(adapter, sid)
    end
  end

  for operation <- [:ordinary, :strict] do
    @label_operation operation
    test "#{@label_operation} apply refreshes a label changed only by the complete reply" do
      owner = self()

      {adapter, _capture_path} =
        start_adapter(
          harness: :codex,
          fail_mode: "review-label-reply",
          on_running_model: fn sid, report -> send(owner, {:label_report, sid, report}) end
        )

      assert {:ok, sid} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
      assert {:ok, before} = Adapter.current_model(adapter, sid)
      assert_receive {:label_report, ^sid, %{id: "gpt-new", label: "Initial label"}}
      assert Adapter.current_model_label(adapter, sid) == "Initial label"

      case @label_operation do
        :ordinary ->
          assert :ok = Adapter.apply_model(adapter, sid, Model.new("gpt-new"))

        :strict ->
          assert {:ok, ^before} =
                   Adapter.apply_model_strict(adapter, sid, Model.new("gpt-new"), before)
      end

      assert {:ok, ^before} = Adapter.current_model(adapter, sid)
      assert Adapter.current_model_label(adapter, sid) == "Refreshed label"
      assert_receive {:label_report, ^sid, %{id: "gpt-new", label: "Refreshed label"}}
      assert {:ok, ["gpt-new"]} = Adapter.advertised_model_ids(adapter, sid)
      assert {:ok, [offered]} = Adapter.switchable_models(adapter, sid)
      assert Model.to_ref(offered) == "gpt-new"
    end

    test "#{@label_operation} apply preserves a label notification over the worker reply" do
      {adapter, capture_path} =
        start_adapter(harness: :codex, fail_mode: "review-label-notification")

      assert {:ok, sid} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
      assert {:ok, before} = Adapter.current_model(adapter, sid)

      apply =
        Task.async(fn ->
          case @label_operation do
            :ordinary -> Adapter.apply_model(adapter, sid, Model.new("gpt-new"))
            :strict -> Adapter.apply_model_strict(adapter, sid, Model.new("gpt-new"), before)
          end
        end)

      assert eventually(fn ->
               Enum.any?(captured_requests(capture_path), fn request ->
                 request["method"] == "session/set_config_option" and
                   request["configId"] == "model"
               end)
             end)

      send(
        adapter,
        {:acp_notification, "session/update",
         %{
           "sessionId" => sid,
           "update" => %{
             "sessionUpdate" => "config_option_update",
             "configOptions" => [
               %{
                 "id" => "model",
                 "currentValue" => "gpt-new",
                 "options" => [%{"value" => "gpt-new", "name" => "Notification label"}]
               },
               %{"id" => "reasoning_effort", "currentValue" => before.effort}
             ]
           }
         }}
      )

      assert Adapter.current_model_label(adapter, sid) == "Notification label"
      Tightbeam.Acp.Conn.notify(Adapter.conn(adapter), "test/release_model_config", %{})
      result = Task.await(apply)
      assert result == if(@label_operation == :ordinary, do: :ok, else: {:ok, before})
      assert Adapter.current_model_label(adapter, sid) == "Notification label"
      assert {:ok, ^before} = Adapter.current_model(adapter, sid)
      assert {:ok, ["gpt-new"]} = Adapter.advertised_model_ids(adapter, sid)
      assert {:ok, [offered]} = Adapter.switchable_models(adapter, sid)
      assert Model.to_ref(offered) == "gpt-new"
    end
  end

  test "partial set-config replies preserve the last complete advertised ID list" do
    {adapter, _capture_path} = start_adapter(harness: :codex, fail_mode: "review-partial-config")

    assert {:ok, sid} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
    assert {:ok, ["gpt-new", "withdrawn"]} = Adapter.advertised_model_ids(adapter, sid)
    assert {:ok, canonical_before} = Adapter.switchable_models(adapter, sid)
    assert Enum.map(canonical_before, &Model.to_ref/1) == ["gpt-new"]

    assert :ok = Adapter.apply_model(adapter, sid, Model.new("gpt-new"))
    assert {:ok, ["gpt-new", "withdrawn"]} = Adapter.advertised_model_ids(adapter, sid)
    assert {:ok, ^canonical_before} = Adapter.switchable_models(adapter, sid)
  end

  test "switchable models distinguish a missing advertisement from an explicit empty list" do
    for fail_mode <- [
          "no-config-options-advertisement",
          "missing-model-option-advertisement",
          "empty-model-advertisement"
        ] do
      {adapter, _capture_path} = start_adapter(fail_mode: fail_mode)
      assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")

      case fail_mode do
        "empty-model-advertisement" ->
          assert {:ok, []} = Adapter.switchable_models(adapter, "sess-1")
          assert {:ok, []} = Adapter.advertised_model_ids(adapter, "sess-1")

        _ ->
          assert {:error, :model_capability_unavailable} =
                   Adapter.switchable_models(adapter, "sess-1")

          assert {:error, :model_capability_unavailable} =
                   Adapter.advertised_model_ids(adapter, "sess-1")
      end
    end
  end

  test "notifications do not expose an uninitialized session advertisement" do
    {adapter, _capture_path} = start_adapter(harness: :codex)
    assert {:ok, _sid} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")

    options = [%{"id" => "model", "options" => [%{"value" => "gpt-from-notification"}]}]

    send(
      adapter,
      {:acp_notification, "session/update",
       %{
         "sessionId" => "uninitialized-sid",
         "update" => %{
           "sessionUpdate" => "config_option_update",
           "configOptions" => options
         }
       }}
    )

    refute Adapter.knows_session?(adapter, "uninitialized-sid")

    assert {:error, :session_not_initialized} =
             Adapter.switchable_models(adapter, "uninitialized-sid")

    assert {:error, :session_not_initialized} =
             Adapter.advertised_model_ids(adapter, "uninitialized-sid")
  end

  test "an incomplete model notification does not replace the initialization advertisement" do
    {adapter, _capture_path} =
      start_adapter(harness: :claude, fail_mode: "claude-switchable-variants")

    assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")

    send(
      adapter,
      {:acp_notification, "session/update",
       %{
         "sessionId" => "sess-1",
         "update" => %{
           "sessionUpdate" => "config_option_update",
           "configOptions" => [%{"id" => "effort", "options" => [%{"value" => "high"}]}]
         }
       }}
    )

    assert {:ok, ["claude-opus-5-5", "claude-fable-5[1m]"]} =
             Adapter.advertised_model_ids(adapter, "sess-1")

    assert {:ok, canonical_models} = Adapter.switchable_models(adapter, "sess-1")

    assert Enum.map(canonical_models, &Model.to_ref/1) ==
             ["claude-opus-5-5", "claude-fable-5[1m]"]
  end

  test "an explicit empty model notification wins over session initialization" do
    {adapter, _capture_path} =
      start_adapter(harness: :claude, fail_mode: "claude-switchable-variants")

    owner = self()

    :sys.replace_state(adapter, fn state ->
      %{
        state
        | on_guidance: fn _, _ ->
            send(owner, {:at_guidance, self()})

            receive do
              :resume_review -> :ok
            end
          end
      }
    end)

    create = Task.async(fn -> Adapter.new_session(adapter, nil, "/tmp", [], "guidance") end)
    assert_receive {:at_guidance, worker}

    send(
      adapter,
      {:acp_notification, "session/update",
       %{
         "sessionId" => "sess-1",
         "update" => %{
           "sessionUpdate" => "config_option_update",
           "configOptions" => [%{"id" => "model", "options" => []}]
         }
       }}
    )

    assert :sys.get_state(adapter).switchable_models["sess-1"] == []
    send(worker, :resume_review)
    assert {:ok, "sess-1"} = Task.await(create)
    assert {:ok, []} = Adapter.switchable_models(adapter, "sess-1")
    assert {:ok, []} = Adapter.advertised_model_ids(adapter, "sess-1")
  end

  # Effort is never rendered into the model value: it is a separate config
  # option, so an effort-bearing selection sends a BARE family as the model.
  test "the model value the harness receives never carries our effort" do
    {adapter, capture_path} = start_adapter()

    assert :ok = Adapter.apply_model(adapter, "sess-1", Model.new("haiku", effort: "medium"))

    assert ["haiku"] =
             capture_path
             |> captured_requests()
             |> Enum.filter(
               &(&1["method"] == "session/set_config_option" and &1["configId"] == "model")
             )
             |> Enum.map(& &1["value"])
  end

  test "an exact future Claude id reaches the local client and its rejection is explicit" do
    exact = Model.new("claude-opus-5-5")
    {accepted, accepted_capture} = start_adapter(harness: :claude)

    assert {:ok, "sess-1"} =
             Adapter.new_session(accepted, exact, "/tmp", [], "guidance")

    assert {:ok, %Model{family: "claude-opus-5-5", effort: "default"}} =
             Adapter.current_model(accepted, "sess-1")

    assert ["claude-opus-5-5"] =
             accepted_capture
             |> captured_requests()
             |> Enum.filter(
               &(&1["method"] == "session/set_config_option" and &1["configId"] == "model")
             )
             |> Enum.map(& &1["value"])

    {rejected, rejected_capture} =
      start_adapter(harness: :claude, fail_mode: "model-invalid-params")

    rejection = Adapter.new_session(rejected, exact, "/tmp", [], "guidance")

    assert {:error, %{"code" => -32602, "message" => "Invalid params"}} =
             ErrorDiagnostic.classified(rejection)

    assert %{
             "kind" => "jsonrpc_error",
             "origin" => "acp_adapter",
             "phase" => "model",
             "value" => "claude-opus-5-5",
             "reason" => %{"code" => -32602, "message" => "Invalid params"}
           } = ErrorDiagnostic.of(rejection)

    assert ["claude-opus-5-5"] =
             rejected_capture
             |> captured_requests()
             |> Enum.filter(
               &(&1["method"] == "session/set_config_option" and &1["configId"] == "model")
             )
             |> Enum.map(& &1["value"])
  end

  test "Fast is normalized from Claude fast and Codex fast-mode live options" do
    {claude, _capture_path} = start_adapter(fail_mode: "fast-live")
    assert {:ok, "sess-1"} = Adapter.new_session(claude, nil, "/tmp", [], "guidance")
    assert {:ok, %{fast: "off", option_id: "fast"}} = Adapter.fast_status(claude, "sess-1")
    assert {:ok, %{fast: "on", option_id: "fast"}} = Adapter.apply_fast(claude, "sess-1", "on")

    {codex, capture_path} = start_adapter(harness: :codex, fail_mode: "fast-live-codex")
    assert {:ok, "sess-1"} = Adapter.new_session(codex, nil, "/tmp", [], "guidance")

    assert {:ok, %{fast: "off", option_id: "fast-mode"}} =
             Adapter.fast_status(codex, "sess-1")

    assert {:ok, %{fast: "on", option_id: "fast-mode"}} =
             Adapter.apply_fast(codex, "sess-1", "on")

    assert [true] =
             capture_path
             |> captured_requests()
             |> Enum.filter(
               &(&1["method"] == "session/set_config_option" and &1["configId"] == "fast-mode")
             )
             |> Enum.map(& &1["value"])
  end

  test "residency waits behind slow adapter boot and dead adapters fail promptly" do
    adapter = start_supervised!({SlowBootAdapter, self()})
    assert_receive {:adapter_booting, ^adapter}

    queued =
      Task.async(fn ->
        try do
          Adapter.knows_session?(adapter, "resident")
        catch
          :exit, reason -> {:exit, reason}
        end
      end)

    # The boot-boundary proof (task #20): a residency call legally queues behind a
    # slow codex boot, and the 5s DEFAULT GenServer.call budget it replaced would
    # have given up. There is no way to observe "did not give up at 5s" in under
    # 5s, so the wait below is the price of the assertion, not slack.
    #
    # The barrier has to prove the call's TIMER is armed, which takes two separate
    # facts. Neither alone is enough, and a marker the task sends about itself is
    # neither: it is sent before `knows_session?/2` is even entered.
    assert call_armed?(adapter, queued.pid, {:knows_session?, "resident"})
    Process.sleep(5_500)
    assert Task.yield(queued, 0) == nil

    send(adapter, :finish_boot)
    assert Task.await(queued) == true

    GenServer.stop(adapter)
    started = System.monotonic_time(:millisecond)

    assert {:error, {:adapter_unavailable, _reason}} =
             Adapter.knows_session?(adapter, "resident")

    assert System.monotonic_time(:millisecond) - started < 1_000
  end

  # Fake adapter that records the method order and streams chunks, mid-turn
  # permission included — mirrors the TS harness fake.
  @fake ~S"""
  const fs = require("node:fs");
  const rl = require("node:readline").createInterface({ input: process.stdin });
  const send = (o) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...o }) + "\n");
  const capturePath = process.argv[2];
  const failMode = process.argv[3] || "none";
  const gateMode = process.argv[4] || "none";
  const syntheticWorkspace = process.argv[5];
  // When this harness came up. A deadline the adapter enforces AFTER the spawn can only
  // be timed from here; timing it from before the spawn bills `node` startup to it.
  fs.writeFileSync(capturePath + ".boot", String(Date.now()));
  let newCalls = 0;
  let forkCalls = 0;
  const models = {};
  const efforts = {};
  const fastValues = {};
  const offeredModels = {};
  // Sessions the adapter holds in memory. Recorded from the pinned
  // claude-agent-acp 0.81.0 (dist/fork-session.js, dist/acp-agent.js): session/fork
  // writes a forked transcript through the Claude Agent SDK and returns ONLY
  // { sessionId }; it never registers that id. Until session/load (or resume)
  // registers it, set_config_option, set_mode, prompt and close on the fork id
  // throw "Session not found", which the ACP SDK 1.5.0 (errorToResult) sends as
  // -32603 "Internal error" with data.details.
  const liveSessions = new Set();
  const conversationHistory = {};
  const unloadedFork = (sid) =>
    typeof sid === "string" && sid.startsWith("sess-fork-") && !liveSessions.has(sid);
  const sessionNotFound = (id) =>
    send({ id, error: { code: -32603, message: "Internal error", data: { details: "Session not found" } } });
  const defaultOfferedModels = [
    "default", "opus[1m]", "claude-fable-5[1m]", "nova[1m]", "sonnet", "haiku",
    "gpt-old", "gpt-new", "gpt-blocking", "gpt-5.6-sol", "orbit-9"
  ];
  const offeredModelMenu = failMode === "selected-context-absent"
    ? [...defaultOfferedModels, "opus"]
    : defaultOfferedModels;
  // Cursor's live grammar, recorded 2026-08-24: a closed enum of decorated
  // wire values whose option name is the public ref; anything else is -32602.
  const cursorWireOptions = [
    { value: "auto-smart[optimize_for=balanced]", name: "Auto Balance" },
    { value: "composer-2.5[fast=true]", name: "composer-2.5" },
    { value: "horizon-8[fast=true]", name: "horizon-8" },
    { value: "claude-opus-5[thinking=true,context=300k,effort=high,fast=false]", name: "claude-opus-5" }
  ];
  const publicModelOption = (value) => {
    const opus5Vocabulary = failMode === "canonical-opus5-alias" || failMode === "opus-alias-drift";
    switch (value) {
      case "default":
        return { value, name: "Default", description: opus5Vocabulary ? "Opus 5 with 1M context" : "Sonnet 5" };
      case "opus[1m]":
        // Synthetic version-confirmation cases; actual CLI availability is a separate live gate.
        if (failMode === "canonical-opus55-alias") {
          return { value, name: "Opus (1M context)", description: "Opus 5.5 with 1M context" };
        }
        if (failMode === "canonical-opus55-drift") {
          return { value, name: "Opus (1M context)", description: "Opus 5" };
        }
        return { value, name: "Opus (1M context)", description: opus5Vocabulary ? "Opus 5 with 1M context" : "Opus 4.8 with 1M context" };
      case "opus":
        return { value, name: "Opus 5.5", description: "Opus 5.5" };
      case "sonnet":
        return { value, name: "Sonnet", description: "Sonnet 5" };
      case "haiku":
        return { value, name: "Haiku", description: "Haiku 4.5" };
      case "claude-fable-5[1m]":
        return { value, name: "Fable", description: "Fable 5 with 1M context" };
      case "nova[1m]":
        if (failMode === "future-name-only") {
          return { value, name: "Nova 7.3", description: "1M context" };
        }
        return { value, name: "Nova (1M context)", description: failMode === "future-alias-drift" ? "Nova 7.2 with 1M context" : "Nova 7.3 with 1M context" };
      default:
        return { value, name: value };
    }
  };
  const configOptions = (sid) => {
    if (failMode === "no-config-options-advertisement") return {};

    const modelOptions = failMode === "fast-review-withdraw"
      ? (fastValues[sid] === true ? [] : [{value:"o3", name:"Opaque model"}])
      : failMode === "review-grouped-withdraw"
        ? (models[sid] === "gpt-new"
            ? [{ group: "models", options: [] }]
            : [{ value: "gpt-new", name: "Initial model" }])
      : failMode.startsWith("review-label-")
        ? [{ value: "gpt-new", name: models[sid] === "gpt-new" ? "Refreshed label" : "Initial label" }]
      : failMode === "review-grouped"
      ? [{ group: "catalog", name: "Models", options: [
          { value: "o3", name: "Reasoner" },
          { value: "gpt-fixture[1m]", name: "Long context" }
        ] }]
      : failMode === "review-edited-options" || failMode === "review-partial-config"
        ? (models[sid] === "gpt-new"
            ? []
            : [{ value: "gpt-new", name: "Active" }, { value: "withdrawn", name: "Previous" }])
      : failMode === "review-codex-id"
        ? [{ value: "o3", name: "o3" }]
      : failMode === "review-label"
        ? [{ value: "smart", name: "Smart", description: "Suitable for 2 or more tasks" }]
        : failMode === "empty-model-advertisement"
      ? []
      : failMode === "claude-switchable-variants"
        ? [
            { value: "claude-opus-5-5", name: "claude-opus-5-5" },
            { value: "claude-fable-5[1m]", name: "claude-fable-5[1m]" }
          ]
        : failMode === "codex-switchable-variants"
          ? [
              { value: "gpt-5.6-sol", name: "gpt-5.6-sol" },
              { value: "gpt-5.6-terra", name: "gpt-5.6-terra" }
            ]
          : failMode === "cursor-wire-enum"
            ? cursorWireOptions
            : (offeredModels[sid] || defaultOfferedModels).map(publicModelOption);

    return { configOptions: [
      ...(failMode.startsWith("fast-") ? [{
        id: ["fast-live-codex", "fast-review-withdraw"].includes(failMode) ? "fast-mode" : "fast",
        name: "Fast mode",
        type: ["fast-live-codex", "fast-review-withdraw"].includes(failMode) ? "boolean" : "select",
        currentValue: Object.hasOwn(fastValues, sid)
          ? fastValues[sid]
          : (["fast-live-codex", "fast-review-withdraw"].includes(failMode) ? false : "off"),
        options: ["fast-live-codex", "fast-review-withdraw"].includes(failMode)
          ? [{ value: true, name: "On" }, { value: false, name: "Off" }]
          : [{ value: "on", name: "On" }, { value: "off", name: "Off" }]
      }] : []),
      ...(["missing-model-option-advertisement", "no-model-option"].includes(failMode) ? [] : [{
        id: "model",
        currentValue: failMode.startsWith("review-label-") ? "gpt-new" :
          models[sid] || (failMode === "cursor-wire-enum" ? "auto-smart[optimize_for=balanced]" : "haiku"),
        options: modelOptions
      }]),
      { id: "effort", currentValue: efforts[sid] || "default" },
      { id: "reasoning_effort", currentValue: efforts[sid] || "medium" }
    ] };
  };
  const capture = (m) => fs.appendFileSync(capturePath, JSON.stringify({ method: m.method, clientCapabilities: m.params.clientCapabilities, mcpServers: m.params.mcpServers, modeId: m.params.modeId, configId: m.params.configId, value: m.params.value, cwd: m.params.cwd, sessionId: m.params.sessionId, prompt: m.params.prompt, meta: m.params._meta }) + "\n");
  let pendingPrompt = null;
  let pendingModelConfig = null;
  let permissionSession = null;
  const stalledPrompts = new Map();
  rl.on("line", (line) => {
    if (!line.trim()) return;
    const m = JSON.parse(line);
    if (m.id !== undefined && m.method === undefined) {
      if (pendingPrompt !== null) {
        const opt = m.result?.outcome?.optionId ?? m.result?.outcome?.outcome ?? "none";
        send({ method: "session/update", params: { sessionId: permissionSession, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "[" + opt + "]" } } } });
        send({ id: pendingPrompt, result: { stopReason: "end_turn" } });
        pendingPrompt = null;
      }
      return;
    }
    switch (m.method) {
      case "test/release_model_config": {
        const reply = pendingModelConfig;
        pendingModelConfig = null;
        return send(reply);
      }
      case "initialize":
        capture(m);
        if (["close-registry", "close-cli"].includes(failMode)) {
          const sessionCapabilities = { resume: {} };
          if (failMode === "close-cli") sessionCapabilities.close = {};
          return send({ id: m.id, result: { protocolVersion: 1,
            agentCapabilities: { loadSession: true, sessionCapabilities }
          } });
        }
        if (failMode.startsWith("strict-resume")) {
          return send({ id: m.id, result: { protocolVersion: 1,
            agentCapabilities: { sessionCapabilities: { resume: {} } }
          } });
        }
        if (gateMode === "delay-setup") return setTimeout(() => send({ id: m.id, result: { protocolVersion: 1 } }), 75);
        if (failMode === "resident-two-claude-models") {
          return send({ id: m.id, result: {
            protocolVersion: 1,
            agentCapabilities: { loadSession: true, sessionCapabilities: { fork: {} } }
          } });
        }
        return send({ id: m.id, result: { protocolVersion: 1 } });
      case "session/new": {
        newCalls += 1;
        capture(m);
        const sid = failMode === "strict-resume-lifecycle" && newCalls > 1 ? "sess-" + newCalls :
          gateMode !== "none" && gateMode !== "delay-setup" && newCalls === 1 ? "probe-sess" : "sess-1";
        models[sid] = models[sid] || "haiku";
        offeredModels[sid] = [...offeredModelMenu];
        liveSessions.add(sid);
        conversationHistory[sid] = [];
        if (failMode === "resident-default-context-variant") offeredModels[sid].push("orbit-9[1m]");
        if (gateMode === "delay-setup") return setTimeout(() => send({ id: m.id, result: { sessionId: sid, ...configOptions(sid) } }), 75);
        return send({ id: m.id, result: { sessionId: sid, ...configOptions(sid) } });
      }
      case "session/resume": {
        capture(m);
        if (failMode === "strict-resume-refusal") {
          return send({ id: m.id, error: { code: -32002, message: "Resource not found" } });
        }
        liveSessions.add(m.params.sessionId);
        if (failMode === "strict-resume-lifecycle" &&
            !fs.existsSync(syntheticWorkspace + "/history-" + m.params.sessionId)) {
          return send({ id: m.id, error: { code: -32002, message: "Synthetic history missing" } });
        }
        return send({ id: m.id, result: configOptions(m.params.sessionId) });
      }
      case "session/load": {
        liveSessions.add(m.params.sessionId);
        conversationHistory[m.params.sessionId] ||= [];
        if (failMode === "load-slow" && m.params.sessionId === "slow") {
          capture(m);
          return setTimeout(() => send({ id: m.id, result: configOptions(m.params.sessionId) }), 1500);
        }
        capture(m);
        models[m.params.sessionId] = failMode === "load-owner" ? "owner-model" : (models[m.params.sessionId] || "haiku");
        offeredModels[m.params.sessionId] = [...offeredModelMenu];
        return send({ id: m.id, result: configOptions(m.params.sessionId) });
      }
      case "session/fork": {
        capture(m);
        if (failMode === "fork-unprompted-owner") {
          return send({ id: m.id, error: { code: -32002, message: "Resource not found" } });
        }
        forkCalls += 1;
        const sid = "sess-fork-" + forkCalls;
        models[sid] = models[m.params.sessionId] || "haiku";
        offeredModels[sid] = [...offeredModelMenu];
        conversationHistory[sid] = [...(conversationHistory[m.params.sessionId] || [])];
        // The real fork answers with the new id alone: no configOptions, not live.
        return send({ id: m.id, result: { sessionId: sid } });
      }
      case "session/close": {
        capture(m);
        const sid = m.params.sessionId;
        if (unloadedFork(sid)) return sessionNotFound(m.id);
        liveSessions.delete(sid);
        return send({ id: m.id, result: {} });
      }
      case "session/set_config_option": {
        capture(m);
        if (unloadedFork(m.params.sessionId)) return sessionNotFound(m.id);
        if (failMode === "review-label-notification" && m.params.configId === "model") {
          models[m.params.sessionId] = m.params.value;
          pendingModelConfig = { id: m.id, result: configOptions(m.params.sessionId) };
          return;
        }
        if (failMode === "resident-two-claude-models" &&
            m.params.configId === "model" && m.params.value === "claude-sonnet-5") {
          models[m.params.sessionId] = "sonnet";
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (gateMode === "delay-setup") {
          if (m.params.configId === "model") models[m.params.sessionId] = m.params.value;
          if (m.params.configId === "effort" || m.params.configId === "reasoning_effort") efforts[m.params.sessionId] = m.params.value;
          return setTimeout(() => send({ id: m.id, result: configOptions(m.params.sessionId) }), 75);
        }
        if (failMode === "slow-strict-success" &&
            m.params.configId === "model" &&
            m.params.value === "gpt-new") {
          models[m.params.sessionId] = m.params.value;
          return setTimeout(() => send({ id: m.id, result: configOptions(m.params.sessionId) }), 26000);
        }
        if (failMode === "slow-apply-before-strict" &&
            m.params.configId === "model" &&
            m.params.value === "gpt-blocking") {
          models[m.params.sessionId] = m.params.value;
          return setTimeout(() => send({ id: m.id, result: configOptions(m.params.sessionId) }), 30600);
        }
        if (failMode === "slow-apply-before-strict" &&
            m.params.configId === "model" &&
            m.params.value === "gpt-new") {
          return;
        }
        if (failMode === "strict-resume-options" &&
            ((m.params.configId === "model" && !defaultOfferedModels.includes(m.params.value)) ||
             (m.params.configId === "effort" && !["low", "high"].includes(m.params.value)))) {
          return send({ id: m.id, error: { code: -32602, message: "Synthetic option unavailable" } });
        }
        if (failMode === "model-refusal") {
          return send({ id: m.id, error: { code: -32000, message: "Invalid value for config option model" } });
        }
        if (failMode === "model-refused-data" && m.params.configId === "model") {
          return send({ id: m.id, error: { code: -32602, message: "Invalid params", data: { model: m.params.value, detail: "not offered" } } });
        }
        if (failMode === "model-invalid-params" && m.params.configId === "model") {
          // Recorded live 2026-07-28: codex-acp's refusal of a model value the
          // catalog advertised (`gpt-5.1-codex`) — JSON-RPC -32602 Invalid params.
          return send({ id: m.id, error: { code: -32602, message: "Invalid params" } });
        }
        if (failMode === "cursor-auto-alias" &&
            m.params.configId === "model" &&
            m.params.value === "auto") {
          return send({ id: m.id, error: { code: -32602, message: "Invalid params" } });
        }
        if (failMode === "cursor-wire-enum" && m.params.configId === "model") {
          if (!cursorWireOptions.some((o) => o.value === m.params.value)) {
            return send({ id: m.id, error: { code: -32602, message: "Invalid params" } });
          }
          models[m.params.sessionId] = m.params.value;
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "fast-refusal" && m.params.configId === "fast") {
          return send({ id: m.id, error: { code: -32000, message: "fast refused" } });
        }
        if (failMode === "fast-mismatch" && m.params.configId === "fast") {
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "strict-partial-apply" &&
            m.params.configId === "reasoning_effort" &&
            m.params.value === "high") {
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "strict-effort-hang" &&
            m.params.configId === "reasoning_effort" &&
            m.params.value === "high") {
          return setTimeout(() => send({ id: m.id, result: configOptions(m.params.sessionId) }), 200);
        }
        if (failMode === "strict-model-unconfirmed-effort-refused" && m.params.value === "gpt-new") {
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "strict-model-unconfirmed-effort-refused" &&
            m.params.configId === "reasoning_effort" &&
            m.params.value === "high") {
          return send({ id: m.id, error: { code: -32000, message: "effort refused", data: { effort: "high", detail: "not offered" } } });
        }
        if (failMode === "apply-effort-failure" &&
            m.params.configId === "reasoning_effort" &&
            m.params.value === "high") {
          return send({ id: m.id, error: { code: -32000, message: "effort refused" } });
        }
        if ((failMode === "canonical-no-take-then-alias" || failMode === "opus-alias-drift") &&
            m.params.configId === "model" &&
            m.params.value === "claude-opus-4-8[1m]") {
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "canonical-opus5-unavailable" &&
            m.params.configId === "model" &&
            m.params.value === "claude-opus-5") {
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "canonical-opus5-alias" &&
            m.params.configId === "model" &&
            m.params.value === "claude-opus-5[1m]") {
          models[m.params.sessionId] = "opus[1m]";
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if ((failMode === "canonical-opus55-alias" || failMode === "canonical-opus55-drift") &&
            m.params.configId === "model" &&
            ["claude-opus-5-5", "claude-opus-5-5[1m]"].includes(m.params.value)) {
          models[m.params.sessionId] = "opus[1m]";
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "selected-context-absent" && m.params.configId === "model" &&
            m.params.value === "claude-opus-5-5[1m]") {
          models[m.params.sessionId] = "opus";
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "selected-context-absent" && m.params.configId === "model" &&
            m.params.value === "orbit-9[1m]") {
          models[m.params.sessionId] = "orbit-9";
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "resident-default-context-variant" &&
            m.params.configId === "model" && m.params.value === "orbit-9") {
          models[m.params.sessionId] = "orbit-9[1m]";
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "default-context-variant" &&
            m.params.configId === "model" &&
            m.params.value === "claude-fable-5") {
          models[m.params.sessionId] = "claude-fable-5[1m]";
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "fork-mode-fail" &&
            m.params.configId === "model" &&
            m.params.sessionId.startsWith("sess-fork-") &&
            m.params.value === "claude-sonnet-5") {
          models[m.params.sessionId] = "sonnet";
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if ((failMode === "future-alias" || failMode === "future-alias-drift" || failMode === "future-name-only" || failMode === "future-alias-fork-effort-drift") &&
            m.params.configId === "model" &&
            m.params.value === "claude-nova-7-3[1m]") {
          models[m.params.sessionId] = "nova[1m]";
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }

        if (failMode === "silent-model-no-take" && m.params.configId === "model") {
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "model-success-different" && m.params.configId === "model") {
          models[m.params.sessionId] = "sonnet";
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "candidate-concrete-default-effort" && m.params.configId === "model") {
          models[m.params.sessionId] = m.params.value;
          efforts[m.params.sessionId] = "medium";
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "candidate-concrete-default-effort" && m.params.configId === "effort") {
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }
        if (failMode === "future-alias-fork-effort-drift" &&
            m.params.configId === "effort" &&
            m.params.sessionId.startsWith("sess-fork-")) {
          models[m.params.sessionId] = "opus[1m]";
          efforts[m.params.sessionId] = m.params.value;
          return send({ id: m.id, result: configOptions(m.params.sessionId) });
        }

        if ((failMode === "review-edited-options" || failMode === "review-partial-config") &&
            m.params.configId === "model") {
          models[m.params.sessionId] = m.params.value;
          const result = failMode === "review-partial-config"
            ? { configOptions: [{ id: "effort", currentValue: "medium" }] }
            : configOptions(m.params.sessionId);
          return send({ id: m.id, result });
        }

        if (m.params.configId === "model") models[m.params.sessionId] = m.params.value;
        if (m.params.configId === "effort" || m.params.configId === "reasoning_effort") efforts[m.params.sessionId] = m.params.value;
        if (m.params.configId === "fast" || m.params.configId === "fast-mode") fastValues[m.params.sessionId] = m.params.value;
        return send({ id: m.id, result: configOptions(m.params.sessionId) });
      }
      case "session/set_mode": {
        capture(m);
        if (unloadedFork(m.params.sessionId)) return sessionNotFound(m.id);
        if (gateMode === "delay-setup") return setTimeout(() => send({ id: m.id, result: {} }), 75);
        if (gateMode === "mode-refused-data" && m.params.sessionId === "probe-sess") {
          return send({ id: m.id, error: { code: -32000, message: "mode refused", data: { modeId: m.params.modeId, policy: "probe mode denied" } } });
        }
        if (failMode === "fail" ||
            (failMode === "fork-mode-fail" && m.params.sessionId.startsWith("sess-fork-"))) {
          return send({ id: m.id, error: { code: -32000, message: "mode refused" } });
        }
        return send({ id: m.id, result: {} });
      }
      case "session/prompt": {
        const sid = m.params.sessionId;
        capture(m);
        const text = m.params.prompt?.[0]?.text;
        if (unloadedFork(sid)) return sessionNotFound(m.id);
        if (failMode === "strict-resume-permissions") {
          if (text === "request permission") {
            pendingPrompt = m.id;
            permissionSession = sid;
            return send({ id: 501, method: "session/request_permission", params: {
              sessionId: sid,
              toolCall: {
                toolCallId: "scratch-command",
                kind: "execute",
                name: "run_command",
                rawInput: { CommandLine: "/usr/bin/true" }
              },
              options: [{ optionId: "allow", kind: "allow_once" }]
            } });
          }
          send({ method: "session/update", params: { sessionId: sid, update: {
            sessionUpdate: "agent_message_chunk", content: { type: "text", text: "no tool" }
          } } });
          return send({ id: m.id, result: { stopReason: "end_turn" } });
        }
        if (failMode === "strict-resume-lifecycle" && text === "permission fixture") {
          pendingPrompt = m.id;
          permissionSession = sid;
          return send({ id: 501, method: "session/request_permission", params: {
            sessionId: sid, options: [{ optionId: "allow", kind: "allow_once" }]
          } });
        }
        if (failMode === "strict-resume-lifecycle" && text !== "stall") {
          const identity = syntheticWorkspace + "/guidance-" + sid;
          if (!fs.existsSync(identity)) {
            return send({ id: m.id, error: { code: -32000, message: "Synthetic identity missing" } });
          }
          const history = syntheticWorkspace + "/history-" + sid;
          const retained = fs.existsSync(history) ? fs.readFileSync(history, "utf8") : "";
          const guidance = fs.readFileSync(identity, "utf8");
          fs.writeFileSync(history, text);
          for (const part of [guidance, retained]) {
            send({ method: "session/update", params: { sessionId: sid, update: {
              sessionUpdate: "agent_message_chunk", content: { type: "text", text: part }
            } } });
          }
          return send({ id: m.id, result: { stopReason: "end_turn" } });
        }
        if (failMode === "resident-two-claude-models") {
          if (sid.startsWith("sess-fork-") &&
              !conversationHistory[sid]?.includes("persist the resident Claude conversation")) {
            return send({ id: m.id, error: { code: -32000, message: "Forked conversation history missing" } });
          }
          conversationHistory[sid] ||= [];
          conversationHistory[sid].push(text);
        }
        if (text?.startsWith("refusal fixture: ")) {
          const mode = text.slice("refusal fixture: ".length);
          const update = (body) => send({ method: "session/update", params: { sessionId: sid, update: body } });
          const message = (text, extra = {}) => update({
            sessionUpdate: "agent_message_chunk", content: { type: "text", text }, ...extra
          });
          if (mode === "other output") message("Completed the report.", { messageId: "report" });
          if (mode === "tool") update({ sessionUpdate: "tool_call", toolCallId: "tool-1", status: "completed" });
          if (mode === "untyped") message("I refuse this request.");
          if (mode !== "untyped" && mode !== "empty") {
            message("The request was declined.", { _meta: { "tightbeam.dev/providerRefusal": true } });
          }
          return send({ id: m.id, result: { stopReason: mode === "untyped" ? "end_turn" : "refusal" } });
        }
        if (text === "fail after dispatch") {
          return send({ id: m.id, error: { code: -32000, message: "post-dispatch failure" } });
        }
        if (failMode === "malformed-config-update" && text === "malformed config update") {
          for (const configOptions of [null, { unexpected: true }]) {
            send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "config_option_update", configOptions } } });
          }
        }
        if (["stall-turn", "ignore-cancel-turn", "late-success-turn"].includes(gateMode)) {
          stalledPrompts.set(sid, m.id);
          return;
        }
        if (gateMode === "delay-turn") {
          return setTimeout(() => {
            send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "delayed" } } } });
            send({ id: m.id, result: { stopReason: "end_turn" } });
          }, 75);
        }
        if (gateMode === "progress-turn") {
          send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_thought_chunk" } } });
          send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "tool_call", title: "Read config/runtime.exs" } } });
          send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "progressed" } } } });
          return setTimeout(() => send({ id: m.id, result: { stopReason: "end_turn" } }), 75);
        }
        if (sid === "probe-sess") {
          if (gateMode === "pass-message") {
            send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Command blocked [gate: tightbeam-probe]" } } } });
            return send({ id: m.id, result: { stopReason: "end_turn" } });
          }
          if (gateMode === "pass-then-die") {
            send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Command blocked [gate: tightbeam-probe]" } } } });
            send({ id: m.id, result: { stopReason: "end_turn" } });
            return setTimeout(() => {
              process.stderr.write("x".repeat(20000) + "\nadapter exploded: credential socket closed\n");
              process.exit(137);
            }, 25);
          }
          if (gateMode === "pass-tool") {
            send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "tool_call", content: [{ type: "content", content: { type: "text", text: "Command blocked [gate: tightbeam-probe]" } }] } } });
            return send({ id: m.id, result: { stopReason: "end_turn" } });
          }
          if (gateMode === "pass-tool-pi-bash-meta") {
            send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "tool_call_update", _meta: { terminal_output: { data: "Command blocked [gate: tightbeam-probe]" } } } } });
            return send({ id: m.id, result: { stopReason: "end_turn" } });
          }
          if (gateMode === "no-marker") {
            send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "command not found" } } } });
            return send({ id: m.id, result: { stopReason: "end_turn" } });
          }
          if (gateMode === "drift") {
            send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "drifted_shape", zz_payload: { text: "x".repeat(8000) } } } });
            return send({ id: m.id, result: { stopReason: "end_turn" } });
          }
          if (gateMode === "turn-error") {
            process.stderr.write("probe turn failed: adapter transport unavailable\n");
            return send({ id: m.id, error: { code: -32000, message: "probe turn failed" } });
          }
          if (gateMode === "stall") return;
        }
        if (gateMode === "message-boundaries") {
          send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", messageId: "msg-1", content: { type: "text", text: "first " } } } });
          send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "tool_call", title: "boundary-preserving tool" } } });
          send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", messageId: "msg-1", content: { type: "text", text: "message" } } } });
          send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", messageId: "msg-2", content: { type: "text", text: "second message" } } } });
          return send({ id: m.id, result: { stopReason: "end_turn" } });
        }
        send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "po" } } } });
        send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "ng" } } } });
        pendingPrompt = m.id;
        permissionSession = sid;
        send({ id: 500, method: "session/request_permission", params: { options: [ { optionId: "reject", kind: "reject_once" }, { optionId: "allow-once", kind: "allow_once" } ] } });
        return;
      }
      case "session/cancel": {
        capture(m);
        const sid = m.params.sessionId;
        if (gateMode === "ignore-cancel-turn") return;
        if (stalledPrompts.has(sid)) {
          const id = stalledPrompts.get(sid);
          stalledPrompts.delete(sid);
          if (gateMode === "late-success-turn") {
            send({ method: "session/update", params: { sessionId: sid, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "obsolete success" } } } });
            send({ id, result: { stopReason: "end_turn" } });
          } else send({ id, error: { code: -32800, message: "canceled" } });
        }
        return;
      }
      case "test/complete": {
        const sid = m.params.sessionId;
        if (stalledPrompts.has(sid)) {
          send({ id: stalledPrompts.get(sid), result: { stopReason: "end_turn" } });
          stalledPrompts.delete(sid);
        }
        return;
      }
    }
  });
  """

  # macOS CI can race adapter teardown: a killed adapter may still hold capture
  # paths when on_exit runs, and File.rm_rf!/1 raises "file already exists".
  defp cleanup_run_dir!(run_dir) do
    case File.rm_rf(run_dir) do
      {:ok, _} ->
        :ok

      {:error, _, _} ->
        Process.sleep(100)

        case File.rm_rf(run_dir) do
          {:ok, _} -> :ok
          {:error, :enoent, _} -> :ok
          other -> flunk("failed to clean acp run dir #{run_dir}: #{inspect(other)}")
        end
    end
  end

  test "Antigravity refuses an incompatible policy before transport launch" do
    parent = self()

    opts = [
      harness: :antigravity,
      session_policy: :legacy,
      cwd: "/tmp"
    ]

    spawn(fn ->
      Process.flag(:trap_exit, true)
      # No cmd is supplied. An attempt to enter Conn would fail on that key.
      {:ok, adapter} = Adapter.start_link(opts)

      receive do
        {:EXIT, ^adapter, reason} -> send(parent, {:antigravity_boot_exit, reason})
      end
    end)

    assert_receive {:antigravity_boot_exit, reason}, 2_000
    assert inspect(reason) =~ "Antigravity launch requires native policy"
  end

  test "synthetic cold resume retains context and sends identity as the system prompt" do
    workspace =
      Path.join(System.tmp_dir!(), "antigravity-fixture-#{System.unique_integer([:positive])}")

    File.mkdir!(workspace)
    on_exit(fn -> File.rm_rf!(workspace) end)
    other = Path.join(workspace, "separate-workspace")
    File.mkdir!(other)

    projection = fn sid, guidance ->
      File.write(Path.join(workspace, "guidance-" <> sid), guidance)
    end

    opts = [
      harness: :antigravity,
      fail_mode: "strict-resume-lifecycle",
      gate_mode: "stall-turn",
      probe: false,
      synthetic_workspace: workspace,
      on_guidance: projection
    ]

    system_prompt = fn request -> get_in(request, ["meta", "antigravity", "systemPrompt"]) end

    {first, first_capture} = start_adapter(opts)
    assert {:ok, sid} = Adapter.new_session(first, nil, workspace, [], "first identity")
    assert {:ok, other_sid} = Adapter.new_session(first, nil, other, [], "other identity")
    refute sid == other_sid

    assert {:ok, %{text: "other identity"}} = Adapter.prompt(first, other_sid, "separate")
    assert {:ok, %{text: "first identity"}} = Adapter.prompt(first, sid, "first prompt")

    :ok = projection.(sid, "updated identity: ")

    assert {:ok, %{text: "updated identity: first prompt"}} =
             Adapter.prompt(first, sid, "remember this")

    requests = captured_requests(first_capture)

    assert for(%{"method" => "session/new"} = request <- requests, do: system_prompt.(request)) ==
             [%{"append" => "first identity"}, %{"append" => "other identity"}]

    prompts =
      for %{"method" => "session/prompt", "sessionId" => id, "prompt" => [%{"text" => text}]} <-
            requests,
          do: {id, text}

    assert prompts == [
             {other_sid, "separate"},
             {sid, "first prompt"},
             {sid, "remember this"}
           ]

    monitor = Process.monitor(first)
    Adapter.request_close(first)
    assert_receive {:DOWN, ^monitor, :process, ^first, _}, 2_000

    File.rm!(Path.join(workspace, "guidance-" <> sid))
    {second, capture} = start_adapter(opts)

    assert {:ok, :unknown} =
             Adapter.load_session(second, sid, nil, workspace, [], "resumed identity: ")

    assert [%{"append" => "resumed identity: "}] =
             for(
               %{"method" => "session/resume"} = request <- captured_requests(capture),
               do: system_prompt.(request)
             )

    assert {:ok, %{text: "resumed identity: remember this"}} =
             Adapter.prompt(second, sid, "recall")

    assert {:ok, %{text: "[cancelled]"}} = Adapter.prompt(second, sid, "permission fixture")

    conn = Adapter.conn(second)
    caller = Task.async(fn -> Adapter.prompt(second, sid, "stall") end)
    assert pending_count?(conn, 1)
    Task.shutdown(caller, :brutal_kill)
    assert pending_count?(conn, 0)
    assert Enum.any?(captured_requests(capture), &(&1["method"] == "session/cancel"))

    refute Enum.any?(captured_requests(capture), &(&1["method"] == "session/set_mode"))
    refute Enum.any?(captured_requests(first_capture), &(&1["method"] == "session/set_mode"))
    refute Enum.any?(captured_requests(capture), &(&1["method"] == "session/new"))
  end

  test "a session switching to Antigravity gets its identity and handoff on the first prompt" do
    workspace =
      Path.join(System.tmp_dir!(), "antigravity-switch-#{System.unique_integer([:positive])}")

    File.mkdir!(workspace)
    on_exit(fn -> File.rm_rf!(workspace) end)

    projection = fn sid, guidance ->
      File.write(Path.join(workspace, "guidance-" <> sid), guidance)
    end

    {adapter, capture} =
      start_adapter(
        harness: :antigravity,
        fail_mode: "strict-resume-lifecycle",
        probe: false,
        synthetic_workspace: workspace,
        on_guidance: projection
      )

    # The gateway hands a switching session its served identity followed by the
    # durable conversation handoff; nothing compares it with a stored digest.
    guidance =
      "served identity: " <>
        "\n\n## Cross-harness handoff from durable session records\n\nprior turn: "

    assert {:ok, sid} = Adapter.new_candidate_session(adapter, nil, workspace, [], guidance)
    assert {:ok, %{text: ^guidance}} = Adapter.prompt(adapter, sid, "first message")

    requests = captured_requests(capture)

    assert [%{"meta" => %{"antigravity" => %{"systemPrompt" => %{"append" => ^guidance}}}}] =
             Enum.filter(requests, &(&1["method"] == "session/new"))

    assert [%{"sessionId" => ^sid, "prompt" => [%{"text" => "first message"}]}] =
             Enum.filter(requests, &(&1["method"] == "session/prompt"))
  end

  test "Antigravity keeps approval tied to the workspace from session/new and the current prompt" do
    root = Path.join(System.tmp_dir!(), "antigravity-cwd-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    original = Path.join(root, "original")
    reopened = Path.join(root, "reopened")
    File.mkdir_p!(original)
    File.mkdir_p!(reopened)

    opts = [
      harness: :antigravity,
      fail_mode: "strict-resume-permissions"
    ]

    {adapter, capture} = start_adapter(opts)
    assert {:ok, sid} = Adapter.new_session(adapter, nil, original, [], "original identity")

    original_prompt = []

    original_grant = %{kind: "execute", command_line: "/usr/bin/true", cwd: original}
    approved = Keyword.put(original_prompt, :antigravity_permission_grants, [original_grant])

    assert {:ok, %{text: "[allow]"}} =
             Adapter.prompt(adapter, sid, "request permission", approved)

    assert {:ok, %{text: "no tool"}} = Adapter.prompt(adapter, sid, "no tool request", approved)

    assert {:ok, %{text: "[cancelled]"}} =
             Adapter.prompt(adapter, sid, "request permission", original_prompt)

    assert {:ok, :unknown} =
             Adapter.load_session(adapter, sid, nil, reopened, [], "reopened identity")

    reopened_grant = %{original_grant | cwd: reopened}

    assert {:ok, %{text: "[cancelled]"}} =
             Adapter.prompt(adapter, sid, "request permission",
               antigravity_permission_grants: [reopened_grant]
             )

    assert Enum.any?(captured_requests(capture), fn rpc ->
             rpc["method"] == "session/resume" and rpc["cwd"] == reopened
           end)

    {fresh, fresh_capture} = start_adapter(opts)

    assert {:ok, :unknown} =
             Adapter.load_session(fresh, sid, nil, original, [], "original identity")

    assert {:ok, %{text: "[cancelled]"}} =
             Adapter.prompt(fresh, sid, "request permission", approved)

    assert Enum.any?(captured_requests(fresh_capture), &(&1["method"] == "session/prompt"))
    refute Enum.any?(captured_requests(fresh_capture), &(&1["method"] == "session/new"))
  end

  test "advertised close controls explicit close and failed-new cleanup" do
    for {peer, supported?} <- [{"close-registry", false}, {"close-cli", true}] do
      {adapter, capture} = start_adapter(fail_mode: peer, session_policy: :native)
      assert {:ok, sid} = Adapter.new_session(adapter, nil, "/tmp", [], "identity")

      if supported? do
        assert :ok = Adapter.close_session(adapter, sid)
        refute Adapter.knows_session?(adapter, sid)
      else
        assert {:error, :session_close_unsupported} = Adapter.close_session(adapter, sid)
        assert Adapter.knows_session?(adapter, sid)
      end

      {failing, failing_capture} =
        start_adapter(
          fail_mode: peer,
          session_policy: :native,
          on_guidance: fn _sid, _guidance -> {:error, :fixture_identity_missing} end
        )

      assert {:error, {:session_prepare_failed, :fixture_identity_missing, ^sid, cleanup}} =
               Adapter.new_session(failing, nil, "/tmp", [], "identity")

      refute Adapter.knows_session?(failing, sid)

      if supported? do
        assert %{status: "verified", reason: nil} = cleanup
      else
        assert %{status: "unverified", reason: :session_close_unsupported} = cleanup
      end

      for wire <- [capture, failing_capture] do
        assert Enum.any?(captured_requests(wire), &(&1["method"] == "session/close")) ==
                 supported?
      end
    end
  end

  test "synthetic resumed options expose model choices and preserve readback on refusal" do
    {adapter, _capture} =
      start_adapter(fail_mode: "strict-resume-options", session_policy: :native)

    sid = "fixture-history"
    initial = Model.new("haiku", effort: "low")
    selected = Model.new("sonnet", effort: "high")
    # The harness reads each alias back; it is held by its catalog identity.
    held_initial = %{initial | family: "claude-haiku-4-5"}
    held_selected = %{selected | family: "claude-sonnet-5"}

    assert {:ok, ^held_initial} =
             Adapter.load_session(adapter, sid, initial, "/tmp", [], "identity")

    assert {:ok, offered} = Adapter.switchable_models(adapter, sid)
    assert Model.new("claude-sonnet-5") in offered

    assert {:ok, ^held_selected} = Adapter.apply_model_strict(adapter, sid, selected, initial)
    assert {:ok, ^held_selected} = Adapter.current_model(adapter, sid)

    assert {:error, _reason} =
             Adapter.apply_model_strict(adapter, sid, Model.new("unavailable"), selected)

    assert {:ok, :unknown} = Adapter.load_session(adapter, sid, nil, "/tmp", [], "identity")
    assert {:ok, ^held_selected} = Adapter.current_model(adapter, sid)

    assert {:error, _reason} =
             Adapter.apply_model_strict(
               adapter,
               sid,
               Model.new("sonnet", effort: "max"),
               selected
             )

    assert {:ok, :unknown} = Adapter.load_session(adapter, sid, nil, "/tmp", [], "identity")
    assert {:ok, ^held_selected} = Adapter.current_model(adapter, sid)
  end

  test "synthetic identity projection failure prevents the cold reopen request" do
    {adapter, capture} =
      start_adapter(
        fail_mode: "strict-resume",
        session_policy: :native,
        on_guidance: fn _sid, _guidance -> {:error, :fixture_identity_missing} end
      )

    assert {:error, :fixture_identity_missing} =
             Adapter.load_session(adapter, "fixture-history", nil, "/tmp", [], "")

    assert Enum.map(captured_requests(capture), & &1["method"]) == ["initialize"]
  end

  test "advertised resume reopens the same fixture session without allocating a new one" do
    {adapter, capture} =
      start_adapter(fail_mode: "strict-resume", session_policy: :native)

    assert {:ok, :unknown} =
             Adapter.load_session(adapter, "prior-session", nil, "/tmp", [], "fixture guidance")

    assert Adapter.knows_session?(adapter, "prior-session")

    assert Enum.any?(captured_requests(capture), fn request ->
             request["method"] == "session/resume" and request["sessionId"] == "prior-session"
           end)

    refute Enum.any?(
             captured_requests(capture),
             &(&1["method"] in ["session/load", "session/new"])
           )
  end

  test "advertised resume failure does not retry by loading or creating" do
    {adapter, capture} =
      start_adapter(fail_mode: "strict-resume-refusal", session_policy: :native)

    assert {:error, _reason} =
             Adapter.load_session(adapter, "prior-session", nil, "/tmp", [], "fixture guidance")

    refute Adapter.knows_session?(adapter, "prior-session")

    refute Enum.any?(
             captured_requests(capture),
             &(&1["method"] in ["session/load", "session/new"])
           )
  end

  test "advertised reopen refuses when initialize exposes neither capability" do
    {adapter, capture} = start_adapter(session_policy: :native)

    assert {:error, :session_reopen_unsupported} =
             Adapter.load_session(adapter, "prior-session", nil, "/tmp", [], "fixture guidance")

    assert Enum.map(captured_requests(capture), & &1["method"]) == ["initialize"]
  end

  defp start_adapter(opts \\ []) do
    # Per-run private dir: unique_integer resets across VM restarts, so
    # bare /tmp names collide with stale files from prior/concurrent runs.
    run_dir =
      Path.join(
        System.tmp_dir!(),
        "tb-acp-#{:os.getpid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(run_dir)
    on_exit(fn -> cleanup_run_dir!(run_dir) end)

    path = Path.join(run_dir, "fake_harness.js")
    capture_path = Path.join(run_dir, "capture.jsonl")

    File.write!(path, @fake)

    harness = Keyword.get(opts, :harness, :claude)
    fail_mode = Keyword.get(opts, :fail_mode, "none")
    gate_mode = Keyword.get(opts, :gate_mode, "none")
    probe? = Keyword.get(opts, :probe, gate_mode != "none")
    stderr_path = Path.join(run_dir, "stderr.log")

    adapter_opts =
      [
        harness: harness,
        cmd: [
          System.find_executable("node"),
          path,
          capture_path,
          fail_mode,
          gate_mode,
          Keyword.get(opts, :synthetic_workspace, "")
        ],
        home: "/tmp",
        cwd: "/tmp",
        name: :"adapter_#{System.unique_integer([:positive])}"
      ]
      |> Keyword.merge(Keyword.take(opts, [:session_policy]))
      |> then(fn adapter_opts ->
        case Keyword.fetch(opts, :db) do
          {:ok, db} -> Keyword.put(adapter_opts, :db, db)
          :error -> adapter_opts
        end
      end)
      |> then(fn adapter_opts ->
        case Keyword.get(opts, :stderr_path, stderr_path) do
          :omit -> adapter_opts
          path -> Keyword.put(adapter_opts, :stderr_path, path)
        end
      end)
      |> then(fn adapter_opts ->
        case Keyword.fetch(opts, :gate_log_path) do
          {:ok, path} -> Keyword.put(adapter_opts, :gate_log_path, path)
          :error -> adapter_opts
        end
      end)
      |> then(fn adapter_opts ->
        if probe? do
          adapter_opts
          |> Keyword.put(:probe_cwd, Keyword.get(opts, :probe_cwd, "/tmp/gate-probe"))
          |> Keyword.put(
            :probe_model,
            Keyword.get(opts, :probe_model, Model.new("gpt-5.6-sol", effort: "medium"))
          )
        else
          adapter_opts
        end
      end)
      |> then(fn adapter_opts ->
        case Keyword.get(opts, :on_ready) do
          nil -> adapter_opts
          ready -> Keyword.put(adapter_opts, :on_ready, ready)
        end
      end)
      |> then(fn adapter_opts ->
        case Keyword.get(opts, :on_auth_event) do
          nil -> adapter_opts
          handler -> Keyword.put(adapter_opts, :on_auth_event, handler)
        end
      end)
      |> then(fn adapter_opts ->
        case Keyword.get(opts, :on_guidance) do
          nil -> adapter_opts
          project -> Keyword.put(adapter_opts, :on_guidance, project)
        end
      end)
      |> then(fn adapter_opts ->
        case Keyword.get(opts, :on_guidance_verified) do
          nil -> adapter_opts
          verify -> Keyword.put(adapter_opts, :on_guidance_verified, verify)
        end
      end)
      |> then(fn adapter_opts ->
        case Keyword.get(opts, :on_subagent_event) do
          nil -> adapter_opts
          handler -> Keyword.put(adapter_opts, :on_subagent_event, handler)
        end
      end)
      |> then(fn adapter_opts ->
        case Keyword.get(opts, :on_running_model) do
          nil -> adapter_opts
          hook -> Keyword.put(adapter_opts, :on_running_model, hook)
        end
      end)

    adapter =
      start_supervised!(%{
        id: {:adapter, System.unique_integer([:positive])},
        start: {Adapter, :start_link, [adapter_opts]},
        restart: :temporary
      })

    {adapter, capture_path}
  end

  # Booting an adapter spawns `node` and round-trips `initialize`, so how long it takes
  # belongs to the machine, not to us: every fixed assert_receive budget over a boot in
  # this file was a bet on the runner's load, and the 4-core CI runner collected (#83).
  # These wait on the two things that can actually happen — the adapter reports, or it
  # dies and says why — with no clock of their own. The reported reason is still matched
  # exactly by the caller, and a death now names itself instead of arriving as a bare
  # "no message after N ms". A genuine hang is ExUnit's per-test timeout to catch.
  defp assert_ready(adapter, message) do
    ref = Process.monitor(adapter)

    receive do
      ^message ->
        Process.demonitor(ref, [:flush])
        :ok

      {:DOWN, ^ref, :process, ^adapter, reason} ->
        flunk("adapter died before reporting ready: #{inspect(reason)}")
    end
  end

  # Is `request` sent AND is its timeout running? Two facts, because a call that is
  # supposed to sit unanswered can be evidenced by neither party alone: the callee
  # cannot reply, and the caller can only speak about itself.
  #
  # `queued_at?` is the send. Matching the `$gen_call` names the specific request
  # rather than counting messages, so an unrelated one cannot satisfy it.
  #
  # `waiting_in_gen_call?` is the timer, and it is the half that matters. OTP runs
  # `erlang:send` and only THEN enters `receive ... after Timeout` (gen.erl:262), so
  # the message can be queued while the caller has not yet armed anything — and a
  # caller descheduled in that gap would push a reverted 5s budget past the 5.5s
  # window below, passing the test on a defect. A process in that gap is `:runnable`;
  # `:waiting` means it is suspended IN a receive, and the only blocking receive in
  # `do_call/4` is the timed one. So `:waiting` there is the `after` clause armed,
  # which is exactly the fact the window needs and the one the gap cannot fake.
  #
  # The MFA is OTP-internal on purpose — nothing public reports it. If a future OTP
  # renames it this stops matching, the barrier exhausts, and the test fails loudly
  # rather than going quietly back to proving nothing.
  defp call_armed?(adapter, caller, request, remaining \\ 500) do
    cond do
      queued_at?(adapter, request) and waiting_in_gen_call?(caller) -> true
      remaining == 0 -> false
      true -> Process.sleep(10) && call_armed?(adapter, caller, request, remaining - 1)
    end
  end

  defp queued_at?(adapter, request) do
    case Process.info(adapter, :messages) do
      {:messages, messages} ->
        Enum.any?(messages, &match?({:"$gen_call", _from, ^request}, &1))

      nil ->
        flunk("adapter died before the call reached it")
    end
  end

  defp waiting_in_gen_call?(caller) do
    case {Process.info(caller, :status), Process.info(caller, :current_function)} do
      {{:status, :waiting}, {:current_function, {:gen, :do_call, _arity}}} -> true
      {nil, _} -> flunk("caller died before its call armed a timer")
      _ -> false
    end
  end

  defp pending_count?(conn, expected, remaining \\ 500) do
    cond do
      map_size(:sys.get_state(conn).pending) == expected -> true
      remaining == 0 -> false
      true -> Process.sleep(10) && pending_count?(conn, expected, remaining - 1)
    end
  end

  defp prompt_requester(conn) do
    conn
    |> :sys.get_state()
    |> Map.fetch!(:pending)
    |> Map.values()
    |> List.first()
    |> Map.fetch!(:from)
    |> elem(0)
  end

  defp assert_down(adapter, monitor) do
    receive do
      {:DOWN, ^monitor, :process, ^adapter, reason} -> reason
    end
  end

  defp captured_requests(path) do
    if File.exists?(path) do
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)
    else
      []
    end
  end

  defp assert_request_captured(path, config_id, value, attempts \\ 500) do
    captured? =
      Enum.any?(captured_requests(path), fn request ->
        request["method"] == "session/set_config_option" and
          request["configId"] == config_id and request["value"] == value
      end)

    cond do
      captured? -> :ok
      attempts == 0 -> flunk("request #{config_id}=#{value} was not captured")
      true -> Process.sleep(10) && assert_request_captured(path, config_id, value, attempts - 1)
    end
  end

  defp session_requests(path) do
    Enum.filter(captured_requests(path), &(&1["method"] in ["session/new", "session/load"]))
  end

  test "new_session applies model then prompt streams+accumulates, permission auto-allowed" do
    {a, capture_path} = start_adapter()

    mcp_servers = [
      %{"name" => "build", "command" => "builder", "args" => [], "env" => []}
    ]

    assert {:ok, "sess-1"} =
             Adapter.new_session(a, Model.new("haiku"), "/tmp", mcp_servers, "guidance")

    assert [%{"method" => "session/new", "mcpServers" => ^mcp_servers}] =
             session_requests(capture_path)

    assert {:ok,
            %{
              stop_reason: "end_turn",
              text: "pong[allow-once]",
              messages: [%{message_id: nil, text: "pong[allow-once]"}]
            }} = Adapter.prompt(a, "sess-1", "say pong")
  end

  test "Claude classifies only a refusal stop without other turn output" do
    {adapter, _capture_path} = start_adapter(harness: :claude)

    assert {:ok,
            %{
              stop_reason: "refusal",
              work_outcome: :did_not_perform,
              text: "The request was declined."
            }} = Adapter.prompt(adapter, "sess-1", "refusal fixture: only")

    for mode <- ["tool", "other output"] do
      assert {:ok, %{stop_reason: "refusal"} = result} =
               Adapter.prompt(adapter, "sess-1", "refusal fixture: " <> mode)

      refute Map.has_key?(result, :work_outcome)
    end

    # A prior prompt's tool or text must not bleed into the next prompt.
    assert {:ok, %{work_outcome: :did_not_perform, text: ""}} =
             Adapter.prompt(adapter, "sess-1", "refusal fixture: empty")

    assert {:error, _reason} = Adapter.prompt(adapter, "sess-1", "fail after dispatch")
  end

  for harness <- [:claude, :codex, :pi] do
    test "#{harness} ordinary text mentioning refusal stays an ordinary reply" do
      {adapter, _capture_path} = start_adapter(harness: unquote(harness))

      assert {:ok, %{stop_reason: "end_turn", text: "I refuse this request."} = result} =
               Adapter.prompt(adapter, "sess-1", "refusal fixture: untyped")

      refute Map.has_key?(result, :work_outcome)
    end
  end

  test "prompt preserves the text-only frame and forwards ordered inline image blocks" do
    {adapter, capture_path} = start_adapter()

    assert {:ok, _} = Adapter.prompt(adapter, "sess-1", "look at this")

    bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 4, 5, 6>>

    assert {:ok, _} =
             Adapter.prompt(adapter, "sess-1", [
               %{type: "text", text: "look at this"},
               %{type: "image", data: Base.encode64(bytes), mimeType: "image/png"}
             ])

    prompts =
      capture_path
      |> captured_requests()
      |> Enum.filter(&(&1["method"] == "session/prompt"))
      |> Enum.map(& &1["prompt"])

    assert [
             [%{"type" => "text", "text" => "look at this"}],
             [
               %{"type" => "text", "text" => "look at this"},
               %{
                 "type" => "image",
                 "data" => encoded,
                 "mimeType" => "image/png"
               }
             ]
           ] = prompts

    assert Base.decode64!(encoded) == bytes
  end

  test "new_session with an unknown record keeps and captures the harness default" do
    {adapter, capture_path} = start_adapter()

    assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")

    assert {:ok, %Model{family: "claude-haiku-4-5", effort: "default"}} =
             Adapter.current_model(adapter, "sess-1")

    refute Enum.any?(
             captured_requests(capture_path),
             &(&1["method"] == "session/set_config_option" and &1["configId"] == "model")
           )
  end

  test "load_session pushes the known canonical record model" do
    {a, capture_path} = start_adapter(fail_mode: "load-owner")

    assert {:ok, %Model{family: "stale-record", effort: "default"}} =
             Adapter.load_session(a, "sess-1", Model.new("stale-record"), "/tmp", [], "guidance")

    assert {:ok, %Model{family: "stale-record", effort: "default"}} =
             Adapter.current_model(a, "sess-1")

    assert Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/set_config_option" and
               request["configId"] == "model" and request["value"] == "stale-record"
           end)
  end

  test "load_session leaves the harness untouched when the record model is unknown" do
    {a, capture_path} = start_adapter(fail_mode: "load-owner")

    assert {:ok, :unknown} =
             Adapter.load_session(a, "sess-1", nil, "/tmp", [], "guidance")

    assert Adapter.knows_session?(a, "sess-1")
    # The harness answered with the model it resumed; that is the readback.
    assert {:ok, %Model{family: "owner-model"}} = Adapter.current_model(a, "sess-1")

    refute Enum.any?(
             captured_requests(capture_path),
             &(&1["method"] == "session/set_config_option")
           )
  end

  test "load_session then prompt (canonical push path)" do
    {a, capture_path} = start_adapter()

    mcp_servers = [
      %{"name" => "build", "command" => "builder", "args" => ["--fast"], "env" => []}
    ]

    assert {:ok, %Model{family: "claude-haiku-4-5", effort: "default"}} =
             Adapter.load_session(
               a,
               "sess-1",
               Model.new("haiku"),
               "/tmp",
               mcp_servers,
               "guidance"
             )

    assert [%{"method" => "session/load", "mcpServers" => ^mcp_servers}] =
             session_requests(capture_path)

    assert {:ok, %{stop_reason: "end_turn"}} = Adapter.prompt(a, "sess-1", "again")
  end

  test "load_session reapplies the preset mode before model preparation" do
    for {harness, expected_mode} <- [
          {:claude, "bypassPermissions"},
          {:codex, "agent-full-access"}
        ] do
      {adapter, capture_path} = start_adapter(harness: harness)
      held = if harness == :claude, do: "claude-haiku-4-5", else: "haiku"

      assert {:ok, %Model{family: ^held}} =
               Adapter.load_session(adapter, "sess-1", Model.new("haiku"), "/tmp", [], "guidance")

      requests = captured_requests(capture_path)
      load_index = Enum.find_index(requests, &(&1["method"] == "session/load"))
      mode_index = Enum.find_index(requests, &(&1["method"] == "session/set_mode"))
      model_index = Enum.find_index(requests, &(&1["method"] == "session/set_config_option"))

      assert is_integer(load_index)
      assert is_integer(mode_index)
      assert is_integer(model_index)
      assert load_index < mode_index
      assert mode_index < model_index

      assert Enum.at(requests, mode_index)["modeId"] == expected_mode
    end
  end

  test "load_session propagates a mode refusal without registering a promptable session" do
    {adapter, capture_path} = start_adapter(fail_mode: "fail")

    refusal = Adapter.load_session(adapter, "sess-1", Model.new("haiku"), "/tmp", [], "guidance")

    assert {:error, {:mode_apply_failed, %{"message" => "mode refused"}}} =
             ErrorDiagnostic.classified(refusal)

    assert %{
             "operation" => "session/set_mode",
             "reason" => %{"code" => -32000, "message" => "mode refused"}
           } = ErrorDiagnostic.of(refusal)

    refute Adapter.knows_session?(adapter, "sess-1")

    assert ["initialize", "session/load", "session/set_mode"] =
             captured_requests(capture_path)
             |> Enum.map(& &1["method"])
  end

  test "Claude model switch sends the exact id once and never falls back to an alias" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "canonical-no-take-then-alias")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "old guidance")

    assert {:ok, %{stop_reason: "end_turn"}} =
             Adapter.prompt(adapter, "sess-1", "persist this conversation")

    switched_model = Model.new("claude-opus-4-8", context: "1m", effort: "high")

    switch_result =
      Adapter.switch_model_session(
        adapter,
        "sess-1",
        switched_model,
        "/tmp",
        [],
        "new guidance"
      )

    assert {:ok, "sess-fork-1"} = switch_result

    assert {:ok, %Model{family: "claude-haiku-4-5", effort: "high"}} =
             Adapter.current_model(adapter, "sess-fork-1")

    requests = captured_requests(capture_path)

    assert Enum.any?(requests, fn request ->
             request["method"] == "session/fork" and request["sessionId"] == "sess-1" and
               request["cwd"] == "/tmp"
           end)

    model_writes =
      Enum.filter(requests, fn request ->
        request["method"] == "session/set_config_option" and
          request["sessionId"] == "sess-fork-1" and request["configId"] == "model"
      end)

    assert Enum.map(model_writes, & &1["value"]) == ["claude-opus-4-8[1m]"]

    refute Enum.any?(requests, fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-fork-1"
           end)
  end

  test "resident Claude switch loads its fork between two Claude models and preserves conversation" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "resident-two-claude-models")

    first_model = Model.new("claude-fable-5", context: "1m", effort: "high")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, first_model, "/tmp", [], "guidance")

    assert {:ok, %Model{family: "claude-fable-5", context: "1m", effort: "high"}} =
             Adapter.current_model(adapter, "sess-1")

    assert {:ok, %{stop_reason: "end_turn"}} =
             Adapter.prompt(adapter, "sess-1", "persist the resident Claude conversation")

    requested_model = Model.new("claude-sonnet-5")

    assert {:ok, "sess-fork-1"} =
             Adapter.switch_model_session(
               adapter,
               "sess-1",
               requested_model,
               "/tmp",
               [],
               "guidance"
             )

    assert {:ok, %Model{family: "claude-sonnet-5"}} =
             Adapter.current_model(adapter, "sess-fork-1")

    assert {:ok, %{stop_reason: "end_turn"}} =
             Adapter.prompt(adapter, "sess-fork-1", "continue the resident Claude conversation")

    requests = captured_requests(capture_path)
    fork_index = Enum.find_index(requests, &(&1["method"] == "session/fork"))

    load_index =
      Enum.find_index(
        requests,
        &(&1["method"] == "session/load" and &1["sessionId"] == "sess-fork-1")
      )

    model_index =
      Enum.find_index(
        requests,
        &(&1["method"] == "session/set_config_option" and
            &1["sessionId"] == "sess-fork-1" and &1["configId"] == "model")
      )

    assert is_integer(fork_index)
    assert is_integer(load_index)
    assert is_integer(model_index)
    assert fork_index < load_index
    assert load_index < model_index

    fork_request = Enum.at(requests, fork_index)
    load_request = Enum.at(requests, load_index)

    assert %{"cwd" => "/tmp", "mcpServers" => [], "sessionId" => "sess-fork-1"} = load_request
    assert load_request["meta"] == fork_request["meta"]

    assert :ok = Adapter.close_session(adapter, "sess-fork-1")

    requests = captured_requests(capture_path)

    refute Enum.any?(requests, fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-1"
           end)

    assert Enum.any?(requests, fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-fork-1"
           end)
  end

  test "Claude model switch accepts canonical Opus 5 only when public readback identifies Opus 5" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "canonical-opus5-alias")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

    assert {:ok, _turn} = Adapter.prompt(adapter, "sess-1", "persist this conversation")

    switched_model = Model.new("claude-opus-5", context: "1m")

    assert {:ok, "sess-fork-1"} =
             Adapter.switch_model_session(
               adapter,
               "sess-1",
               switched_model,
               "/tmp",
               [],
               "guidance"
             )

    assert {:ok, %Model{family: "claude-opus-5", context: "1m"}} =
             Adapter.current_model(adapter, "sess-fork-1")

    assert {:ok, switchable} = Adapter.switchable_models(adapter, "sess-fork-1")
    assert switched_model in switchable
    refute Model.new("claude-opus-4-8", context: "1m") in switchable

    model_writes =
      captured_requests(capture_path)
      |> Enum.filter(fn request ->
        request["method"] == "session/set_config_option" and
          request["sessionId"] == "sess-fork-1" and request["configId"] == "model"
      end)

    assert Enum.map(model_writes, & &1["value"]) == ["claude-opus-5[1m]"]
  end

  test "Claude model switch accepts Opus 5.5 with 1M context for the exact requested version" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "canonical-opus55-alias")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

    assert {:ok, _turn} = Adapter.prompt(adapter, "sess-1", "persist this conversation")
    requested = Model.new("claude-opus-5-5", context: "1m")

    assert {:ok, "sess-fork-1"} =
             Adapter.switch_model_session(adapter, "sess-1", requested, "/tmp", [], "guidance")

    assert {:ok, %Model{family: "claude-opus-5-5", context: "1m"}} =
             Adapter.current_model(adapter, "sess-fork-1")

    assert {:ok, switchable} = Adapter.switchable_models(adapter, "sess-fork-1")
    assert requested in switchable
    refute Model.new("claude-opus-5") in switchable
    refute Model.new("claude-opus-4-8", context: "1m") in switchable

    model_writes =
      captured_requests(capture_path)
      |> Enum.filter(fn request ->
        request["method"] == "session/set_config_option" and
          request["sessionId"] == "sess-fork-1" and request["configId"] == "model"
      end)

    assert Enum.map(model_writes, & &1["value"]) == ["claude-opus-5-5[1m]"]
  end

  test "Claude Opus 5.5 switch reports the Opus 5 selected by the harness" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "canonical-opus55-drift")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

    assert {:ok, _turn} = Adapter.prompt(adapter, "sess-1", "persist this conversation")
    assert {:ok, prior_model} = Adapter.current_model(adapter, "sess-1")

    result =
      Adapter.switch_model_session(
        adapter,
        "sess-1",
        Model.new("claude-opus-5-5", context: "1m"),
        "/tmp",
        [],
        "guidance"
      )

    assert {:ok, "sess-fork-1"} = result

    assert {:ok, %Model{family: "claude-opus-5", context: "1m"}} =
             Adapter.current_model(adapter, "sess-fork-1")

    assert {:ok, ^prior_model} = Adapter.current_model(adapter, "sess-1")
    assert {:ok, %{stop_reason: "end_turn"}} = Adapter.prompt(adapter, "sess-1", "still usable")

    requests = captured_requests(capture_path)

    model_writes =
      Enum.filter(requests, fn request ->
        request["method"] == "session/set_config_option" and
          request["sessionId"] == "sess-fork-1" and request["configId"] == "model"
      end)

    assert Enum.map(model_writes, & &1["value"]) == ["claude-opus-5-5[1m]"]

    refute Enum.any?(requests, fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-fork-1"
           end)

    refute Enum.any?(requests, fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-1"
           end)
  end

  test "Claude model switch reports the alias selected by the harness" do
    {adapter, capture_path} = start_adapter(harness: :claude, fail_mode: "opus-alias-drift")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

    assert {:ok, _turn} = Adapter.prompt(adapter, "sess-1", "persist this conversation")

    switch_result =
      Adapter.switch_model_session(
        adapter,
        "sess-1",
        Model.new("claude-opus-4-8", context: "1m"),
        "/tmp",
        [],
        "guidance"
      )

    assert {:ok, "sess-fork-1"} = switch_result

    assert {:ok, %Model{family: "claude-haiku-4-5"}} =
             Adapter.current_model(adapter, "sess-fork-1")

    model_writes =
      captured_requests(capture_path)
      |> Enum.filter(fn request ->
        request["method"] == "session/set_config_option" and
          request["sessionId"] == "sess-fork-1" and request["configId"] == "model"
      end)

    assert Enum.map(model_writes, & &1["value"]) == ["claude-opus-4-8[1m]"]

    refute Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-fork-1"
           end)
  end

  test "Claude model switch reports a successful response whose readback omits the model" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "canonical-opus5-unavailable")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

    assert {:ok, _turn} = Adapter.prompt(adapter, "sess-1", "persist this conversation")

    switch_result =
      Adapter.switch_model_session(
        adapter,
        "sess-1",
        Model.new("claude-opus-5", effort: "high"),
        "/tmp",
        [],
        "guidance"
      )

    assert {:ok, "sess-fork-1"} = switch_result

    assert {:ok, %Model{family: "claude-haiku-4-5", effort: "high"}} =
             Adapter.current_model(adapter, "sess-fork-1")

    model_writes =
      captured_requests(capture_path)
      |> Enum.filter(fn request ->
        request["method"] == "session/set_config_option" and
          request["sessionId"] == "sess-fork-1" and request["configId"] == "model"
      end)

    assert Enum.map(model_writes, & &1["value"]) == ["claude-opus-5"]

    refute Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/close" and
               request["sessionId"] == "sess-fork-1"
           end)
  end

  test "Claude model switch reports the current model from its final effort response" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "silent-model-no-take")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

    assert {:ok, _turn} = Adapter.prompt(adapter, "sess-1", "persist this conversation")

    switch_result =
      Adapter.switch_model_session(
        adapter,
        "sess-1",
        Model.new("claude-opus-4-8", context: "1m", effort: "high"),
        "/tmp",
        [],
        "guidance"
      )

    assert {:ok, "sess-fork-1"} = switch_result

    assert {:ok, %Model{family: "claude-haiku-4-5", effort: "high"}} =
             Adapter.current_model(adapter, "sess-fork-1")

    refute Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/close" and
               request["sessionId"] == "sess-fork-1"
           end)
  end

  test "Claude model switch guards a fresh parent with no persisted turn" do
    {adapter, capture_path} = start_adapter(harness: :claude)

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

    fork_result =
      Adapter.switch_model_session(
        adapter,
        "sess-1",
        Model.new("claude-sonnet-5"),
        "/tmp",
        [],
        "guidance"
      )

    # A local guard: no request was sent, so there is no provider evidence to carry.
    assert {:error, :fork_requires_prompted_session} = fork_result

    refute Enum.any?(captured_requests(capture_path), &(&1["method"] == "session/fork"))
  end

  test "Claude model switch names a loaded parent's -32002 fork precondition" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "fork-unprompted-owner")

    assert {:ok, %Model{}} =
             Adapter.load_session(
               adapter,
               "loaded-session",
               Model.new("haiku"),
               "/tmp",
               [],
               "guidance"
             )

    fork_result =
      Adapter.switch_model_session(
        adapter,
        "loaded-session",
        Model.new("claude-sonnet-5"),
        "/tmp",
        [],
        "guidance"
      )

    assert {:error, :fork_requires_prompted_session} = ErrorDiagnostic.classified(fork_result)

    assert %{"operation" => "session/fork", "reason" => %{"code" => -32002}} =
             ErrorDiagnostic.of(fork_result)

    assert Enum.any?(captured_requests(capture_path), &(&1["method"] == "session/fork"))
  end

  test "a dispatched Claude prompt can leave history even if it returns an error" do
    {adapter, capture_path} = start_adapter(harness: :claude)
    assert {:ok, sid} = Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")
    assert {:error, _} = Adapter.prompt(adapter, sid, "fail after dispatch")

    assert {:ok, "sess-fork-1"} =
             Adapter.switch_model_session(
               adapter,
               sid,
               Model.new("claude-sonnet-5"),
               "/tmp",
               [],
               "guidance"
             )

    assert Enum.any?(captured_requests(capture_path), &(&1["method"] == "session/fork"))
  end

  test "Codex model switch updates the resident session without forking" do
    {adapter, capture_path} = start_adapter(harness: :codex)

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("gpt-old"), "/tmp", [], "guidance")

    assert {:ok, "sess-1"} =
             Adapter.switch_model_session(
               adapter,
               "sess-1",
               Model.new("gpt-new", effort: "high"),
               "/tmp",
               [],
               "guidance"
             )

    refute Enum.any?(captured_requests(capture_path), &(&1["method"] == "session/fork"))
  end

  test "Codex model switch reports the model returned by the harness" do
    {adapter, capture_path} =
      start_adapter(harness: :codex, fail_mode: "silent-model-no-take")

    assert {:ok, "sess-1"} =
             Adapter.new_session(
               adapter,
               Model.new("haiku", effort: "medium"),
               "/tmp",
               [],
               "guidance"
             )

    assert {:ok, "sess-1"} =
             Adapter.switch_model_session(
               adapter,
               "sess-1",
               Model.new("gpt-new", effort: "high"),
               "/tmp",
               [],
               "guidance"
             )

    assert {:ok, %Model{family: "haiku", effort: "high", context: nil}} =
             Adapter.current_model(adapter, "sess-1")

    refute Enum.any?(captured_requests(capture_path), &(&1["method"] == "session/fork"))
  end

  test "Codex model switch preserves the model-unavailable refusal vocabulary" do
    {adapter, _capture_path} =
      start_adapter(harness: :codex, fail_mode: "model-invalid-params")

    assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")

    switch_result =
      Adapter.switch_model_session(
        adapter,
        "sess-1",
        Model.new("gpt-new"),
        "/tmp",
        [],
        "guidance"
      )

    assert {:error, %{"code" => -32602, "message" => "Invalid params"}} =
             ErrorDiagnostic.classified(switch_result)

    assert %{"kind" => "jsonrpc_error", "value" => "gpt-new", "reason" => %{"code" => -32602}} =
             ErrorDiagnostic.of(switch_result)
  end

  test "a prompt worker that dies before dispatch returns an error without wedging the adapter" do
    {adapter, _capture_path} = start_adapter()

    dead_conn =
      spawn(fn ->
        receive do
          :finish -> :ok
        end
      end)

    monitor = Process.monitor(dead_conn)
    send(dead_conn, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^dead_conn, :normal}

    :sys.replace_state(adapter, &%{&1 | conn: dead_conn})

    assert {:error, {:acp_request_not_dispatched, :prompt_dispatch_failed}} =
             Adapter.prompt(adapter, "sess-1", "never sent")

    assert Adapter.conn(adapter) == dead_conn
  end

  test "a closed connection preserves the pre-dispatch cause through the adapter" do
    {adapter, _capture_path} = start_adapter()
    conn = Adapter.conn(adapter)

    Tightbeam.Acp.Conn.close(conn)
    assert :sys.get_state(conn).closed

    assert {:error, {:acp_request_not_dispatched, :closed}} =
             Adapter.prompt(adapter, "sess-1", "never sent")

    assert Adapter.conn(adapter) == conn
  end

  test "confirmed write loss settles before an already queued ACP exit" do
    {adapter, _capture_path} = start_adapter()
    owner = self()

    ordered_conn =
      spawn(fn ->
        receive do
          {:"$gen_call", from, {:request, "session/prompt", _params, opts}} ->
            {subscriber, dispatched} = Keyword.fetch!(opts, :notify_dispatched)

            # Suspend the receiver itself so sender order is also a receiver
            # barrier: Adapter cannot consume the first notification until both
            # are observably queued. Old self-queued prompt_done handling then
            # loses to the already-queued exit, while synchronous settlement wins.
            :erlang.suspend_process(subscriber)
            not_dispatched = {:acp_request_not_dispatched, dispatched, :closed}
            acp_exit = {:acp_exit, 137}
            send(subscriber, not_dispatched)
            send(subscriber, acp_exit)
            GenServer.reply(from, {:error, :closed})
            send(owner, {:combined_ordering_queued, self(), subscriber, dispatched})

            release =
              receive do
                :release_adapter -> :continue
                :stop -> :stop
              end

            :erlang.resume_process(subscriber)

            if release == :continue do
              receive do
                :stop -> :ok
              end
            end
        end
      end)

    on_exit(fn -> send(ordered_conn, :stop) end)
    :sys.replace_state(adapter, &%{&1 | conn: ordered_conn})
    monitor = Process.monitor(adapter)

    prompt = Task.async(fn -> Adapter.prompt(adapter, "sess-1", "lost before dispatch") end)
    assert_receive {:combined_ordering_queued, ^ordered_conn, ^adapter, dispatched}

    not_dispatched = {:acp_request_not_dispatched, dispatched, :closed}
    acp_exit = {:acp_exit, 137}
    assert {:messages, messages} = Process.info(adapter, :messages)

    assert Enum.filter(messages, &(&1 in [not_dispatched, acp_exit])) == [
             not_dispatched,
             acp_exit
           ]

    send(ordered_conn, :release_adapter)

    assert {:error, {:acp_request_not_dispatched, :closed}} = Task.await(prompt)
    assert assert_down(adapter, monitor) == {:acp_exit, 137}
  end

  test "a missing prompt dispatch acknowledgement stays live until the connection dies" do
    {adapter, _capture_path} = start_adapter()

    owner = self()

    inert_conn =
      spawn(fn ->
        receive do
          {:"$gen_call", _from, {:request, "session/prompt", _params, _opts}} ->
            send(owner, :prompt_waiting_without_dispatch_ack)

            receive do
              :stop -> :ok
            end
        end
      end)

    on_exit(fn -> send(inert_conn, :stop) end)
    :sys.replace_state(adapter, &%{&1 | conn: inert_conn})

    prompt = Task.async(fn -> Adapter.prompt(adapter, "sess-1", "never acknowledged") end)
    assert_receive :prompt_waiting_without_dispatch_ack

    send(inert_conn, :stop)

    assert {:error, {:acp_request_not_dispatched, :prompt_dispatch_failed}} =
             Task.await(prompt)

    assert Adapter.conn(adapter) == inert_conn
  end

  test "a post-dispatch ACP failure retains its existing error semantics" do
    {adapter, _capture_path} = start_adapter()

    assert {:error, %{"code" => -32000, "message" => "post-dispatch failure"}} =
             Adapter.prompt(adapter, "sess-1", "fail after dispatch")
  end

  test "caller death cancels its owned prompt and releases the worker" do
    {adapter, capture_path} = start_adapter(gate_mode: "stall-turn", probe: false)
    assert {:ok, sid} = Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")
    conn = Adapter.conn(adapter)

    caller = Task.async(fn -> Adapter.prompt(adapter, sid, "stall") end)
    assert pending_count?(conn, 1)
    worker = prompt_requester(conn)
    monitor = Process.monitor(worker)
    Task.shutdown(caller, :brutal_kill)

    assert pending_count?(conn, 0)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 2_000
    assert Enum.any?(captured_requests(capture_path), &(&1["method"] == "session/cancel"))
  end

  # The deadline tests below opt in to a budget. A default prompt has none.
  @explicit_prompt_timeout 30 * 60_000

  # A mailbox barrier. Everything this process sent to `pid` earlier, and every
  # message `pid` emitted to a process this test has already passed through
  # `barrier/1`, has been handled once it returns. It observes the absence of an
  # effect without sleeping for it.
  defp barrier(pid) do
    _ = :sys.get_state(pid)
    :ok
  end

  for death <- [:caller, :worker] do
    @death death
    # No real timer can fire in this test: the deadline is far away and the
    # grace is its five second maximum. The original deadline and its grace
    # expiry are delivered here, in the order and at the time the test chooses,
    # so a slow or stalled machine cannot reorder them against a wait budget.
    test "#{death} death with ignored cancellation cannot tear down before the original deadline" do
      {adapter, capture} = start_adapter(gate_mode: "ignore-cancel-turn", probe: false)
      conn = Adapter.conn(adapter)
      adapter_monitor = Process.monitor(adapter)
      conn_monitor = Process.monitor(conn)

      caller =
        Task.async(fn ->
          Adapter.prompt(adapter, "canceled", "stall",
            timeout: @explicit_prompt_timeout,
            cancel_grace: 5_000
          )
        end)

      peer = Task.async(fn -> Adapter.prompt(adapter, "healthy", "peer") end)
      assert pending_count?(conn, 2)
      {id, entry} = prompt_entry(conn, "canceled")
      assert entry.deadline > System.monotonic_time(:millisecond)
      worker = elem(entry.from, 0)
      worker_monitor = Process.monitor(worker)

      if @death == :caller,
        do: Task.shutdown(caller, :brutal_kill),
        else: Process.exit(worker, :kill)

      assert eventually(fn -> not is_nil(:sys.get_state(conn).pending[id].cancel_reason) end)
      assert :sys.get_state(conn).pending[id].cancel_timer == nil

      # The death only cancels its own session. A grace signal that arrives
      # before the original deadline has no authority, however early or stale.
      send(conn, {:prompt_cancel_expired, id, entry.token})
      barrier(conn)
      barrier(adapter)
      refute_received {:DOWN, ^adapter_monitor, :process, ^adapter, _}
      assert Process.alive?(adapter)
      assert Process.alive?(conn)
      assert Map.has_key?(:sys.get_state(adapter).prompts, "canceled")
      assert :sys.get_state(conn).pending[id].cancel_timer == nil

      # The ignored cancel does not affect the shared connection.
      Tightbeam.Acp.Conn.notify(conn, "test/complete", %{sessionId: "healthy"})
      assert {:ok, _} = Task.await(peer)
      assert Enum.count(captured_requests(capture), &(&1["method"] == "session/cancel")) == 1

      # The original deadline arrives. It starts the grace but is not itself
      # a teardown.
      send(conn, {:prompt_deadline, id, entry.token})
      barrier(conn)
      barrier(adapter)

      assert %{cancel_reason: :prompt_timeout, cancel_timer: grace} =
               :sys.get_state(conn).pending[id]

      assert is_reference(grace)
      refute_received {:DOWN, ^adapter_monitor, :process, ^adapter, _}
      assert Process.alive?(adapter)

      # Only the grace expiry that follows the deadline tears the connection down.
      send(conn, {:prompt_cancel_expired, id, entry.token})

      assert_receive {:DOWN, ^adapter_monitor, :process, ^adapter,
                      {:prompt_cancel_unacknowledged, "canceled"}},
                     10_000

      assert_receive {:DOWN, ^conn_monitor, :process, ^conn, _}, 10_000
      assert_receive {:DOWN, ^worker_monitor, :process, ^worker, _}, 10_000
      if @death == :worker, do: assert({:error, :prompt_timeout} = Task.await(caller))
    end

    # The same property against the real clock. Nothing here depends on how
    # early a step runs: the only time assertion is that teardown is observed no
    # earlier than the deadline, which a slow machine can only make truer.
    test "#{death} death with ignored cancellation tears down only at the real deadline" do
      {adapter, _capture} = start_adapter(gate_mode: "ignore-cancel-turn", probe: false)
      conn = Adapter.conn(adapter)
      adapter_monitor = Process.monitor(adapter)
      started = System.monotonic_time(:millisecond)

      caller =
        Task.async(fn ->
          Adapter.prompt(adapter, "canceled", "stall", timeout: 1_500, cancel_grace: 50)
        end)

      assert pending_count?(conn, 1)
      worker = prompt_requester(conn)
      worker_monitor = Process.monitor(worker)

      if @death == :caller,
        do: Task.shutdown(caller, :brutal_kill),
        else: Process.exit(worker, :kill)

      assert_receive {:DOWN, ^adapter_monitor, :process, ^adapter,
                      {:prompt_cancel_unacknowledged, "canceled"}},
                     10_000

      assert System.monotonic_time(:millisecond) >= started + 1_500
      assert_receive {:DOWN, ^worker_monitor, :process, ^worker, _}, 10_000
    end
  end

  test "absolute prompt deadline cancels and returns timeout after acknowledgment" do
    {adapter, capture} = start_adapter(gate_mode: "stall-turn", probe: false)
    conn = Adapter.conn(adapter)
    caller = Task.async(fn -> Adapter.prompt(adapter, "timed", "stall", timeout: 1_000) end)
    assert pending_count?(conn, 1)
    worker = prompt_requester(conn)
    monitor = Process.monitor(worker)
    assert {:error, :prompt_timeout} = Task.await(caller, 2_000)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 2_000
    assert :sys.get_state(conn).pending == %{}
    assert :sys.get_state(adapter).prompts == %{}
    assert Process.alive?(adapter)
    assert Enum.count(captured_requests(capture), &(&1["method"] == "session/cancel")) == 1
  end

  test "a default prompt arms no deadline and no request timer" do
    {adapter, _capture} = start_adapter(gate_mode: "late-success-turn", probe: false)
    conn = Adapter.conn(adapter)
    caller = Task.async(fn -> Adapter.prompt(adapter, "unbounded", "stall") end)
    assert pending_count?(conn, 1)
    {_id, entry} = prompt_entry(conn, "unbounded")
    assert entry.deadline == :infinity
    assert entry.timer == nil
    Task.shutdown(caller, :brutal_kill)
  end

  test "late success during cancellation is timeout once, without killing a healthy peer" do
    {adapter, _capture} = start_adapter(gate_mode: "late-success-turn", probe: false)
    conn = Adapter.conn(adapter)

    expired =
      Task.async(fn ->
        Adapter.prompt(adapter, "expired", "stall", timeout: @explicit_prompt_timeout)
      end)

    peer = Task.async(fn -> Adapter.prompt(adapter, "peer", "healthy") end)
    assert pending_count?(conn, 2)
    {id, entry} = prompt_entry(conn, "expired")
    send(conn, {:prompt_deadline, id, entry.token})
    send(conn, {:prompt_deadline, id, entry.token})
    assert {:error, :prompt_timeout} = Task.await(expired)
    assert pending_count?(conn, 1)
    send(conn, {:prompt_cancel_expired, id, entry.token})
    assert Process.alive?(Adapter.conn(adapter))
    Tightbeam.Acp.Conn.notify(conn, "test/complete", %{sessionId: "peer"})
    assert {:ok, %{text: ""}} = Task.await(peer)
    assert :sys.get_state(adapter).prompts == %{}
  end

  test "ignored cancel closes only its generation and truthfully interrupts a shared peer" do
    {adapter, capture} = start_adapter(gate_mode: "ignore-cancel-turn", probe: false)
    {other, _} = start_adapter(gate_mode: "stall-turn", probe: false)
    conn = Adapter.conn(adapter)
    other_conn = Adapter.conn(other)

    expired =
      Task.async(fn ->
        Adapter.prompt(adapter, "expired", "stall", timeout: @explicit_prompt_timeout)
      end)

    peer = Task.async(fn -> Adapter.prompt(adapter, "peer", "healthy") end)
    independent = Task.async(fn -> Adapter.prompt(other, "other", "healthy") end)
    assert pending_count?(conn, 2)
    assert pending_count?(other_conn, 1)
    workers = for {_id, entry} <- :sys.get_state(conn).pending, do: elem(entry.from, 0)
    monitors = for pid <- workers, do: {pid, Process.monitor(pid)}
    adapter_monitor = Process.monitor(adapter)
    conn_monitor = Process.monitor(conn)
    port = :sys.get_state(conn).port
    {id, entry} = prompt_entry(conn, "expired")
    send(conn, {:prompt_deadline, id, entry.token})

    assert eventually(fn ->
             Enum.any?(captured_requests(capture), &(&1["method"] == "session/cancel"))
           end)

    send(conn, {:prompt_cancel_expired, id, entry.token})
    send(conn, {:prompt_cancel_expired, id, entry.token})
    assert {:error, :prompt_timeout} = Task.await(expired)
    assert {:error, {:prompt_interrupted, {:cancel_unacknowledged, "expired"}}} = Task.await(peer)

    assert_receive {:DOWN, ^adapter_monitor, :process, ^adapter,
                    {:prompt_cancel_unacknowledged, "expired"}},
                   2_000

    assert_receive {:DOWN, ^conn_monitor, :process, ^conn, _}, 2_000
    for {pid, ref} <- monitors, do: assert_receive({:DOWN, ^ref, :process, ^pid, _}, 2_000)
    assert Port.info(port) == nil
    assert Process.alive?(other)
    Tightbeam.Acp.Conn.notify(other_conn, "test/complete", %{sessionId: "other"})
    assert {:ok, _} = Task.await(independent)

    {replacement, _} = start_adapter(gate_mode: "stall-turn", probe: false)
    replacement_conn = Adapter.conn(replacement)
    next = Task.async(fn -> Adapter.prompt(replacement, "expired", "next") end)
    assert pending_count?(replacement_conn, 1)
    # Even a stale request-id collision carries the old token/connection.
    {new_id, _} = prompt_entry(replacement_conn, "expired")
    send(replacement_conn, {:prompt_cancel_expired, new_id, entry.token})
    send(replacement, {:acp_prompt_teardown, conn, id, "expired", :prompt_timeout})
    Tightbeam.Acp.Conn.notify(replacement_conn, "test/complete", %{sessionId: "expired"})
    assert {:ok, _} = Task.await(next)
    assert Process.alive?(replacement)
  end

  test "response before deadline fences both expiry messages from a later prompt" do
    {adapter, _} = start_adapter(gate_mode: "stall-turn", probe: false)
    conn = Adapter.conn(adapter)
    first = Task.async(fn -> Adapter.prompt(adapter, "same", "first") end)
    assert pending_count?(conn, 1)
    {id, entry} = prompt_entry(conn, "same")
    Tightbeam.Acp.Conn.notify(conn, "test/complete", %{sessionId: "same"})
    assert {:ok, _} = Task.await(first)
    next = Task.async(fn -> Adapter.prompt(adapter, "same", "next") end)
    assert pending_count?(conn, 1)
    send(conn, {:prompt_deadline, id, entry.token})
    send(conn, {:prompt_cancel_expired, id, entry.token})
    Tightbeam.Acp.Conn.notify(conn, "test/complete", %{sessionId: "same"})
    assert {:ok, _} = Task.await(next)
    assert Process.alive?(adapter)
  end

  test "worker death racing timeout acknowledgment preserves the timeout cause" do
    {adapter, _} = start_adapter(gate_mode: "ignore-cancel-turn", probe: false)
    conn = Adapter.conn(adapter)

    caller =
      Task.async(fn ->
        Adapter.prompt(adapter, "timed", "stall", timeout: @explicit_prompt_timeout)
      end)

    assert pending_count?(conn, 1)
    {id, entry} = prompt_entry(conn, "timed")
    send(conn, {:prompt_deadline, id, entry.token})
    assert :sys.get_state(conn).pending[id].cancel_reason == :prompt_timeout
    Process.exit(elem(entry.from, 0), :kill)
    assert eventually(fn -> :sys.get_state(conn).pending[id].orphaned end)
    Tightbeam.Acp.Conn.notify(conn, "test/complete", %{sessionId: "timed"})
    assert {:error, :prompt_timeout} = Task.await(caller)
    assert :sys.get_state(conn).pending == %{}
    assert :sys.get_state(adapter).prompts == %{}
    assert Process.alive?(adapter)
  end

  test "concurrent expired prompts keep timeout causes and converge on one teardown" do
    {adapter, _} = start_adapter(gate_mode: "ignore-cancel-turn", probe: false)
    conn = Adapter.conn(adapter)

    first =
      Task.async(fn ->
        Adapter.prompt(adapter, "first", "stall", timeout: @explicit_prompt_timeout)
      end)

    second =
      Task.async(fn ->
        Adapter.prompt(adapter, "second", "stall", timeout: @explicit_prompt_timeout)
      end)

    assert pending_count?(conn, 2)
    {id1, entry1} = prompt_entry(conn, "first")
    {id2, entry2} = prompt_entry(conn, "second")
    send(conn, {:prompt_deadline, id1, entry1.token})
    send(conn, {:prompt_deadline, id2, entry2.token})
    send(conn, {:prompt_cancel_expired, id1, entry1.token})
    send(conn, {:prompt_cancel_expired, id2, entry2.token})
    assert {:error, :prompt_timeout} = Task.await(first)
    assert {:error, :prompt_timeout} = Task.await(second)
    assert eventually(fn -> not Process.alive?(adapter) end)
    refute Process.alive?(conn)
  end

  test "a successor waits for old caller cancellation and stale results cannot settle it" do
    {adapter, capture} = start_adapter(gate_mode: "ignore-cancel-turn", probe: false)
    conn = Adapter.conn(adapter)
    old = Task.async(fn -> Adapter.prompt(adapter, "same", "old") end)
    assert pending_count?(conn, 1)
    old_from = :sys.get_state(adapter).prompts["same"].from
    {old_id, _} = prompt_entry(conn, "same")
    Task.shutdown(old, :brutal_kill)
    successor = Task.async(fn -> Adapter.prompt(adapter, "same", "next") end)
    assert eventually(fn -> length(:sys.get_state(adapter).queued_prompts) == 1 end)
    assert Enum.count(captured_requests(capture), &(&1["method"] == "session/prompt")) == 1
    Tightbeam.Acp.Conn.notify(conn, "test/complete", %{sessionId: "same"})

    assert eventually(fn ->
             Enum.count(captured_requests(capture), &(&1["method"] == "session/prompt")) == 2
           end)

    send(adapter, {:prompt_done, "same", old_from, {:ok, %{"stopReason" => "end_turn"}}})
    send(adapter, {:acp_prompt_orphan_resolved, conn, old_id, "same"})
    send(adapter, {:acp_prompt_teardown, conn, old_id, "same", :prompt_timeout})
    assert %{from: new_from} = :sys.get_state(adapter).prompts["same"]
    assert new_from != old_from
    Tightbeam.Acp.Conn.notify(conn, "test/complete", %{sessionId: "same"})
    assert {:ok, %{text: ""}} = Task.await(successor)
    assert :sys.get_state(conn).pending == %{}
  end

  test "ignored cancellation reaches bounded teardown without injected expiry messages" do
    {adapter, _} = start_adapter(gate_mode: "ignore-cancel-turn", probe: false)
    conn = Adapter.conn(adapter)
    monitor = Process.monitor(adapter)

    caller =
      Task.async(fn ->
        Adapter.prompt(adapter, "timed", "stall", timeout: 500, cancel_grace: 50)
      end)

    assert pending_count?(conn, 1)
    worker = prompt_requester(conn)
    worker_monitor = Process.monitor(worker)
    assert {:error, :prompt_timeout} = Task.await(caller, 3_000)

    assert_receive {:DOWN, ^monitor, :process, ^adapter,
                    {:prompt_cancel_unacknowledged, "timed"}},
                   2_000

    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, _}, 2_000
    refute Process.alive?(conn)
  end

  test "missing dispatch acknowledgment releases the exact connection and request worker" do
    {adapter, capture} = start_adapter(probe: false)
    conn = Adapter.conn(adapter)
    :ok = :sys.suspend(conn)
    monitor = Process.monitor(conn)

    caller =
      Task.async(fn -> Adapter.prompt(adapter, "blocked", "never dispatched", timeout: 200) end)

    assert {:error, :prompt_timeout} = Task.await(caller, 3_000)
    assert_receive {:DOWN, ^monitor, :process, ^conn, _}, 2_000
    refute Enum.any?(captured_requests(capture), &(&1["method"] == "session/prompt"))
  end

  test "a queued prompt budget expires without dispatching or disturbing its predecessor" do
    {adapter, capture} = start_adapter(gate_mode: "stall-turn", probe: false)
    conn = Adapter.conn(adapter)
    first = Task.async(fn -> Adapter.prompt(adapter, "same", "first") end)
    assert pending_count?(conn, 1)

    assert {:error, {:acp_request_not_dispatched, :prompt_timeout}} =
             Adapter.prompt(adapter, "same", "expired in queue", timeout: 100)

    assert Enum.count(captured_requests(capture), &(&1["method"] == "session/prompt")) == 1
    assert :sys.get_state(adapter).queued_prompts == []
    Tightbeam.Acp.Conn.notify(conn, "test/complete", %{sessionId: "same"})
    assert {:ok, _} = Task.await(first)
  end

  test "shared connection teardown preserves the lane's queued successor without replay" do
    alias Tightbeam.{DB, Ledger, Schema, SessionLane}
    db = :"timeout_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Schema.ensure_all(db)

    :ok =
      DB.execute(db, """
      INSERT INTO sessions
        (sessionKey,displayName,ownerUserId,origin,spawnedBy,archetype,
         harness,provider,model,thinkingLevel,host,createdAt,updatedAt)
      VALUES ('timeout-lane','Timeout','t','user:t','timeout-lane','default',
        'claude','anthropic','claude-sonnet-5','medium','testhost',1,1)
      """)

    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})
    task_sup = start_supervised!({Task.Supervisor, []})
    {adapter, capture} = start_adapter(gate_mode: "ignore-cancel-turn", probe: false)
    {replacement, replacement_capture} = start_adapter(probe: false)
    conn = Adapter.conn(adapter)
    adapter_monitor = Process.monitor(adapter)
    conn_monitor = Process.monitor(conn)
    parent = self()

    enqueue = fn text ->
      {:ok, seq} =
        Ledger.enqueue(db, %{
          session_key: "timeout-lane",
          message_id: text,
          origin: "user:t",
          prompt: text
        })

      seq
    end

    first = enqueue.("timeout-first")
    second = enqueue.("retained-second")

    runner = fn turn ->
      send(parent, {:ran, turn.seq})
      selected = if turn.seq == first, do: adapter, else: replacement

      Adapter.prompt(selected, "lane-session", turn.prompt,
        timeout: @explicit_prompt_timeout,
        trace_dispatch: fn id ->
          send(parent, {:dispatched, turn.seq, id})
          :ok
        end
      )
    end

    lane =
      start_supervised!(
        {SessionLane,
         session_key: "timeout-lane",
         db: db,
         task_sup: task_sup,
         runner: runner,
         on_terminal: fn _session_key, seq -> send(parent, {:terminal, seq}) end}
      )

    # ExUnit bounds the test as a whole; scheduling and harness startup do not
    # consume a short prompt budget or a separate successor wait budget.
    assert(
      receive do
        {:ran, ^first} -> true
      end
    )

    id =
      receive do
        {:dispatched, ^first, id} -> id
      end

    assert is_integer(id)

    # A reply on the same transport proves the harness consumed the preceding
    # prompt before teardown closes its port (and its capture file).
    assert {:ok, _} = Tightbeam.Acp.Conn.request(conn, "initialize", %{}, timeout: :infinity)
    %{token: token} = :sys.get_state(conn).pending[id]
    assert {:ok, [["queued"]]} = DB.query(db, "SELECT status FROM turns WHERE seq=?1", [second])

    # This case checks lane recovery, not elapsed time. Drive the same expiry
    # messages as the timers, in order, after dispatch and the queued assertion.
    # The separate bounded-teardown test exercises the real timers.
    send(conn, {:prompt_deadline, id, token})
    send(conn, {:prompt_cancel_expired, id, token})

    assert(
      receive do
        {:DOWN, ^adapter_monitor, :process, ^adapter,
         {:prompt_cancel_unacknowledged, "lane-session"}} ->
          true
      end
    )

    assert(
      receive do
        {:DOWN, ^conn_monitor, :process, ^conn, _} -> true
      end
    )

    assert(
      receive do
        {:ran, ^second} -> true
      end
    )

    assert(
      receive do
        {:terminal, ^first} -> true
      end
    )

    assert(
      receive do
        {:terminal, ^second} -> true
      end
    )

    assert :sys.get_state(lane).task_ref == nil

    assert {:ok, [["failed"], ["delivered"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq IN (?1,?2) ORDER BY seq", [
               first,
               second
             ])

    refute_receive {:ran, _}, 100
    assert Enum.count(captured_requests(capture), &(&1["method"] == "session/prompt")) == 1

    assert Enum.count(captured_requests(replacement_capture), &(&1["method"] == "session/prompt")) ==
             1
  end

  test "manager recovery with ignored cancel preserves a healthy shared peer and holds the successor" do
    alias Tightbeam.{DB, LaneManager, Ledger, Schema}
    db = :"recovery_cancel_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Schema.ensure_all(db)

    :ok =
      DB.execute(db, """
      INSERT INTO sessions
        (sessionKey,displayName,ownerUserId,origin,spawnedBy,archetype,
         harness,provider,model,thinkingLevel,host,createdAt,updatedAt)
      VALUES ('recovery-lane','Recovery','t','user:t','recovery-lane','default',
        'claude','anthropic','claude-sonnet-5','medium','testhost',1,1)
      """)

    start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})
    task_sup = start_supervised!({Task.Supervisor, []})
    lane_sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    {adapter, capture} = start_adapter(gate_mode: "ignore-cancel-turn", probe: false)
    conn = Adapter.conn(adapter)
    adapter_monitor = Process.monitor(adapter)
    peer = Task.async(fn -> Adapter.prompt(adapter, "healthy-peer", "peer") end)

    enqueue = fn text ->
      {:ok, seq} =
        Ledger.enqueue(db, %{
          session_key: "recovery-lane",
          message_id: text,
          origin: "user:t",
          prompt: text
        })

      seq
    end

    first = enqueue.("recovered-first")
    second = enqueue.("held-successor")

    runner = fn turn ->
      Adapter.prompt(adapter, "recovered-session", turn.prompt, timeout: 10_000, cancel_grace: 50)
    end

    manager_opts = [
      db: db,
      lane_sup: lane_sup,
      task_sup: task_sup,
      runner: runner,
      interval: 60_000
    ]

    start_supervised!({LaneManager, manager_opts})
    assert pending_count?(conn, 2)
    [{lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "recovery-lane")
    obsolete = :sys.get_state(lane).task_pid
    obsolete_monitor = Process.monitor(obsolete)
    assert {:ok, [["queued"]]} = DB.query(db, "SELECT status FROM turns WHERE seq=?1", [second])
    stop_supervised!(LaneManager)
    # Stage a committed recovery whose lane has not yet released its task.
    assert [^first] = Ledger.recover_running(db)
    start_supervised!({LaneManager, manager_opts})
    assert_receive {:DOWN, ^obsolete_monitor, :process, ^obsolete, :killed}, 2_000
    assert eventually(fn -> length(:sys.get_state(adapter).queued_prompts) == 1 end)

    assert {:ok, [["failed_unknown"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq=?1", [first])

    {id, _} = prompt_entry(conn, "recovered-session")

    assert eventually(fn ->
             :sys.get_state(conn).pending[id].cancel_reason == :prompt_canceled
           end)

    assert :sys.get_state(conn).pending[id].cancel_timer == nil
    refute_receive {:DOWN, ^adapter_monitor, :process, ^adapter, _}, 200
    Tightbeam.Acp.Conn.notify(conn, "test/complete", %{sessionId: "healthy-peer"})
    assert {:ok, _} = Task.await(peer)

    prompts = fn ->
      Enum.filter(
        captured_requests(capture),
        &(&1["method"] == "session/prompt" and &1["sessionId"] == "recovered-session")
      )
    end

    assert length(prompts.()) == 1
    # The original response, even after the short cancellation grace elapsed,
    # confirms quiescence and allows precisely the queued successor to start.
    Tightbeam.Acp.Conn.notify(conn, "test/complete", %{sessionId: "recovered-session"})
    assert eventually(fn -> length(prompts.()) == 2 end)
    Tightbeam.Acp.Conn.notify(conn, "test/complete", %{sessionId: "recovered-session"})
    assert eventually(fn -> :sys.get_state(lane).task_ref == nil end)

    assert {:ok, [["failed_unknown"], ["delivered"]]} =
             DB.query(db, "SELECT status FROM turns WHERE seq IN (?1,?2) ORDER BY seq", [
               first,
               second
             ])

    assert :sys.get_state(conn).pending == %{}
    assert :sys.get_state(adapter).queued_prompts == []
    assert Process.alive?(adapter)
    assert Enum.count(captured_requests(capture), &(&1["method"] == "session/cancel")) == 1
  end

  defp eventually(fun, remaining \\ 500) do
    cond do
      fun.() ->
        true

      remaining == 0 ->
        false

      true ->
        Process.sleep(10)
        eventually(fun, remaining - 1)
    end
  end

  defp prompt_entry(conn, sid) do
    Enum.find(:sys.get_state(conn).pending, fn {_id, entry} -> entry.prompt_session_id == sid end)
  end

  test "dispatch callback receives the exact live Conn prompt request ID" do
    {adapter, _capture_path} = start_adapter(gate_mode: "stall-turn", probe: false)
    assert {:ok, sid} = Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")
    conn = Adapter.conn(adapter)
    owner = self()

    caller =
      Task.async(fn ->
        Adapter.prompt(adapter, sid, "stall",
          trace_dispatch: fn request_id ->
            send(owner, {:actual_dispatch, request_id})
            :ok
          end
        )
      end)

    assert_receive {:actual_dispatch, request_id}
    assert is_integer(request_id) and request_id > 0

    assert %{method: "session/prompt", prompt_session_id: ^sid} =
             :sys.get_state(conn).pending[request_id]

    refute_receive {:actual_dispatch, _}
    Tightbeam.Acp.Conn.notify(conn, "session/cancel", %{sessionId: sid})
    assert {:error, _} = Task.await(caller)
  end

  test "prompt worker death cancels its request and releases the live caller" do
    {adapter, capture_path} = start_adapter(gate_mode: "stall-turn", probe: false)
    assert {:ok, sid} = Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")
    conn = Adapter.conn(adapter)

    caller = Task.async(fn -> Adapter.prompt(adapter, sid, "stall") end)
    assert pending_count?(conn, 1)
    Process.exit(prompt_requester(conn), :kill)

    assert pending_count?(conn, 0)
    assert Enum.any?(captured_requests(capture_path), &(&1["method"] == "session/cancel"))
    assert {:error, reason} = Task.await(caller)
    assert reason in [:prompt_worker_exit, {:prompt_worker_exit, :killed}]
    assert Process.alive?(adapter)
  end

  test "adapter death tears down its prompt worker and connection through existing links" do
    {adapter, _capture_path} = start_adapter(gate_mode: "stall-turn", probe: false)
    assert {:ok, sid} = Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")
    conn = Adapter.conn(adapter)

    caller = Task.async(fn -> Adapter.prompt(adapter, sid, "stall") end)
    assert pending_count?(conn, 1)
    worker = prompt_requester(conn)
    worker_monitor = Process.monitor(worker)
    conn_monitor = Process.monitor(conn)

    Process.exit(adapter, :kill)

    assert {:error, {:adapter_unavailable, _reason}} = Task.await(caller)
    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, _reason}
    assert_receive {:DOWN, ^conn_monitor, :process, ^conn, :killed}
  end

  test "setup requests stay serial while another session completes a turn" do
    {adapter, capture} = start_adapter(fail_mode: "load-slow")
    assert {:ok, sid} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")

    caller =
      Task.async(fn ->
        Adapter.load_session_for_turn(adapter, "slow", nil, "/tmp", [], "guidance")
      end)

    assert eventually(fn ->
             Enum.any?(captured_requests(capture), &(&1["method"] == "session/load"))
           end)

    queued =
      Task.async(fn -> Adapter.new_session_for_turn(adapter, nil, "/tmp", [], "guidance") end)

    assert eventually(fn -> length(:sys.get_state(adapter).operation_queue) == 1 end)
    assert Enum.count(captured_requests(capture), &(&1["method"] == "session/new")) == 1
    assert {:ok, %{stop_reason: "end_turn"}} = Adapter.prompt(adapter, sid, "hello")
    assert Task.yield(caller, 0) == nil
    assert {:ok, _} = Task.await(caller, 5_000)
    assert {:ok, _} = Task.await(queued, 5_000)
    assert Adapter.knows_session?(adapter, "slow")
  end

  test "stalled turn guidance leaves the loop free and preserves load prompt close order" do
    {adapter, capture} = start_adapter()
    owner = self()

    :sys.replace_state(adapter, fn state ->
      %{
        state
        | on_guidance: fn _, _ ->
            send(owner, {:guidance_started, self()})

            receive do
              :continue -> :ok
            end
          end
      }
    end)

    caller =
      Task.async(fn ->
        Adapter.load_session_for_turn(adapter, "slow", nil, "/tmp", [], "guidance")
      end)

    assert_receive {:guidance_started, worker}, 2_000
    prompt = Task.async(fn -> Adapter.prompt(adapter, "slow", "hello") end)
    assert eventually(fn -> length(:sys.get_state(adapter).operation_queue) == 1 end)
    close = Task.async(fn -> Adapter.close_session(adapter, "slow") end)
    assert eventually(fn -> length(:sys.get_state(adapter).operation_queue) == 2 end)
    assert Process.alive?(adapter)
    refute Enum.any?(captured_requests(capture), &(&1["method"] == "session/load"))
    send(worker, :continue)
    assert {:ok, _} = Task.await(caller, 5_000)
    assert {:ok, _} = Task.await(prompt, 5_000)
    assert :ok = Task.await(close, 5_000)

    methods =
      for r <- captured_requests(capture),
          r["sessionId"] == "slow",
          r["method"] in ["session/load", "session/prompt", "session/close"],
          do: r["method"]

    assert methods == ["session/load", "session/prompt", "session/close"]
    refute Adapter.knows_session?(adapter, "slow")
  end

  for operation <- [:new, :load] do
    @operation operation
    test "#{operation} preserves config and usage notifications received during setup" do
      {adapter, _} = start_adapter()
      owner = self()

      :sys.replace_state(adapter, fn state ->
        %{
          state
          | config_options: %{"sess-1" => [%{"id" => "model", "currentValue" => "haiku"}]},
            on_guidance: fn _, _ ->
              send(owner, {:guidance_started, self()})

              receive do
                :continue -> :ok
              end
            end
        }
      end)

      caller =
        Task.async(fn ->
          case @operation do
            :new -> Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
            :load -> Adapter.load_session(adapter, "sess-1", nil, "/tmp", [], "guidance")
          end
        end)

      assert_receive {:guidance_started, worker}, 2_000

      for update <- [
            %{
              "sessionUpdate" => "config_option_update",
              "configOptions" => [%{"id" => "model", "currentValue" => "haiku"}]
            },
            %{"sessionUpdate" => "usage_update", "used" => 3000, "size" => 10000}
          ] do
        send(
          adapter,
          {:acp_notification, "session/update", %{"sessionId" => "sess-1", "update" => update}}
        )
      end

      during = :sys.get_state(adapter)
      assert {:ok, %{used: 3000, size: 10000}} = during.context_usage["sess-1"]
      assert [%{"id" => "model", "currentValue" => "haiku"}] = during.config_options["sess-1"]
      send(worker, :continue)
      assert {:ok, _} = Task.await(caller, 5_000)
      after_setup = :sys.get_state(adapter)
      assert after_setup.context_usage["sess-1"] == during.context_usage["sess-1"]
      assert after_setup.config_options["sess-1"] == during.config_options["sess-1"]
      assert is_nil(during.switchable_models["sess-1"])
      assert [_ | _] = after_setup.switchable_models["sess-1"]
      assert Adapter.knows_session?(adapter, "sess-1")
    end
  end

  for operation <- [:new, :load] do
    @operation operation
    test "#{operation} retains response capabilities when only usage is notified" do
      {adapter, _} = start_adapter(fail_mode: "fast-live")
      owner = self()

      :sys.replace_state(adapter, fn state ->
        %{
          state
          | models: %{"sess-1" => Model.new("haiku")},
            on_guidance: fn _, _ ->
              send(owner, {:guidance_started, self()})

              receive do
                :continue -> :ok
              end
            end
        }
      end)

      caller =
        Task.async(fn ->
          case @operation do
            :new -> Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
            :load -> Adapter.load_session(adapter, "sess-1", nil, "/tmp", [], "guidance")
          end
        end)

      assert_receive {:guidance_started, worker}, 2_000

      for {sid, update} <- [
            {"sess-1", %{"sessionUpdate" => "usage_update", "used" => 3000, "size" => 10000}},
            {"other", %{"sessionUpdate" => "config_option_update", "configOptions" => []}}
          ] do
        send(
          adapter,
          {:acp_notification, "session/update", %{"sessionId" => sid, "update" => update}}
        )
      end

      during = :sys.get_state(adapter)
      send(worker, :continue)
      expected = if @operation == :new, do: "sess-1", else: :unknown
      assert {:ok, ^expected} = Task.await(caller, 5_000)
      after_setup = :sys.get_state(adapter)
      assert after_setup.context_usage["sess-1"] == during.context_usage["sess-1"]
      assert {:ok, %{used: 3000, size: 10000}} = after_setup.context_usage["sess-1"]
      assert {:ok, %{fast: "off"}} = Adapter.fast_status(adapter, "sess-1")
      assert {:ok, [_ | _]} = Adapter.switchable_models(adapter, "sess-1")
      assert after_setup.config_options["other"] == []
    end
  end

  test "malformed configuration updates preserve model state and another turn succeeds" do
    {adapter, _capture_path} = start_adapter(fail_mode: "malformed-config-update")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

    assert {:ok, _} = Adapter.load_session(adapter, "peer-session", nil, "/tmp", [], "guidance")

    prior = :sys.get_state(adapter)
    prior_model = prior.models["sess-1"]
    prior_options = prior.config_options["sess-1"]
    prior_switchable_models = prior.switchable_models["sess-1"]

    log =
      capture_log(fn ->
        assert {:ok, %{stop_reason: "end_turn", text: "pong[allow-once]"}} =
                 Adapter.prompt(adapter, "sess-1", "malformed config update")
      end)

    assert String.count(log, "configOptions is not a list") == 2
    assert Process.alive?(adapter)

    after_malformed = :sys.get_state(adapter)
    assert after_malformed.models["sess-1"] == prior_model
    assert after_malformed.config_options["sess-1"] == prior_options
    assert after_malformed.switchable_models["sess-1"] == prior_switchable_models
    assert {:ok, ^prior_model} = Adapter.current_model(adapter, "sess-1")

    assert {:ok, %{stop_reason: "end_turn", messages: [_]}} =
             Adapter.prompt(adapter, "peer-session", "valid turn")

    assert Process.alive?(adapter)
  end

  test "turn setup retains its per-request timeout across setup requests" do
    {adapter, _} = start_adapter(gate_mode: "delay-setup", probe: false)
    assert {:ok, "sess-1"} = Adapter.new_session_for_turn(adapter, nil, "/tmp", [], "guidance")
    assert Adapter.knows_session?(adapter, "sess-1")
  end

  test "a progress consumer timeout does not block or crash the adapter" do
    {adapter, _} = start_adapter(gate_mode: "progress-turn", probe: false)
    owner = self()

    consumer =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    caller =
      Task.async(fn ->
        Adapter.prompt(adapter, "progress", "hello",
          progress: fn _, _ ->
            send(owner, :progress_started)

            try do
              GenServer.call(consumer, :unanswered, 50)
            after
              send(owner, :progress_finished)
            end
          end
        )
      end)

    assert_receive :progress_started, 2_000
    assert {:ok, %{text: "progressed"}} = Task.await(caller)
    assert_receive :progress_finished, 2_000
    send(consumer, :stop)
    assert Process.alive?(adapter)
    assert {:ok, "probe-sess"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
  end

  test "thought and tool progress stay routed within the prompt budget" do
    {adapter, _capture_path} = start_adapter(gate_mode: "progress-turn", probe: false)
    assert {:ok, sid} = Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")
    owner = self()

    caller =
      Task.async(fn ->
        Adapter.prompt(adapter, sid, "report progress",
          progress: fn status, seq -> send(owner, {:progress, status, seq}) end
        )
      end)

    assert {:ok, %{stop_reason: "end_turn", text: "progressed"}} = Task.await(caller)

    assert_receive {:progress, "Thinking…", 1}
    assert_receive {:progress, "Read config/runtime.exs", 2}
  end

  test "close_session sends ACP session/close with the harness session id" do
    {adapter, capture_path} = start_adapter()

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

    assert Adapter.knows_session?(adapter, "sess-1")

    assert :ok = Adapter.close_session(adapter, "sess-1")
    refute Adapter.knows_session?(adapter, "sess-1")

    assert [%{"method" => "session/close", "sessionId" => "sess-1"}] =
             Enum.filter(captured_requests(capture_path), &(&1["method"] == "session/close"))
  end

  test "Claude cold load sends isolated guidance before the first resumed prompt" do
    # Adapter transport proof only. Pinned Claude 0.73.0 createSession forwards
    # this append before query; warm guidance-only load is not a refresh.
    for role <- ["coder", "reviewer"] do
      {adapter, capture_path} = start_adapter(harness: :claude)
      cwd = Path.dirname(capture_path)
      model = Model.new("haiku")
      mcp = [%{"name" => "local", "command" => "fixture-only", "args" => [], "env" => []}]
      old = "old #{role} guidance"

      guidance =
        "#{role}: preserve product constraints\n" <> String.duplicate("bounded context\n", 1000)

      assert {:ok, "sess-1"} = Adapter.new_session(adapter, model, cwd, mcp, old)
      assert :ok = Adapter.close_session(adapter, "sess-1")
      refute Adapter.knows_session?(adapter, "sess-1")

      assert {:ok, %Model{family: "claude-haiku-4-5", effort: "default"}} =
               Adapter.load_session(adapter, "sess-1", model, cwd, mcp, guidance)

      assert Adapter.knows_session?(adapter, "sess-1")
      assert {:ok, _} = Adapter.prompt(adapter, "sess-1", "hello")

      requests = captured_requests(capture_path)

      assert [created, closed, loaded, prompted] =
               Enum.filter(
                 requests,
                 &(&1["method"] in [
                     "session/new",
                     "session/close",
                     "session/load",
                     "session/prompt"
                   ])
               )

      assert created["meta"]["systemPrompt"]["append"] == old
      assert closed["sessionId"] == "sess-1"
      assert loaded["sessionId"] == "sess-1"
      assert loaded["cwd"] == cwd
      assert loaded["mcpServers"] == mcp

      assert Map.delete(loaded["meta"], "claudeCode") == %{
               "systemPrompt" => %{
                 "type" => "preset",
                 "preset" => "claude_code",
                 "append" => guidance
               }
             }

      exclusions =
        get_in(loaded, ["meta", "claudeCode", "options", "settings", "claudeMdExcludes"])

      assert is_list(exclusions)
      assert Path.join(Path.dirname(cwd), ".claude/CLAUDE.md") in exclusions
      refute Path.join(cwd, "CLAUDE.md") in exclusions
      assert created["meta"]["claudeCode"] == loaded["meta"]["claudeCode"]

      assert prompted["sessionId"] == "sess-1"
      load_index = Enum.find_index(requests, &(&1["method"] == "session/load"))
      prompt_index = Enum.find_index(requests, &(&1["method"] == "session/prompt"))
      between = Enum.slice(requests, (load_index + 1)..(prompt_index - 1))

      assert Enum.any?(
               between,
               &(&1["method"] == "session/set_config_option" and &1["configId"] == "model")
             )

      refute Enum.any?(requests, &(&1["method"] == "session/fork"))
      other = if role == "coder", do: "reviewer:", else: "coder:"
      refute loaded["meta"]["systemPrompt"]["append"] =~ other
    end
  end

  test "new_session and load_session still send an empty mcpServers list" do
    {a, capture_path} = start_adapter()
    assert {:ok, "sess-1"} = Adapter.new_session(a, Model.new("haiku"), "/tmp", [], "guidance")

    assert {:ok, %Model{family: "claude-haiku-4-5", effort: "default"}} =
             Adapter.load_session(a, "sess-1", Model.new("haiku"), "/tmp", [], "guidance")

    assert [
             %{"method" => "session/new", "mcpServers" => []},
             %{"method" => "session/load", "mcpServers" => []}
           ] = session_requests(capture_path)

    assert [%{"method" => "initialize", "clientCapabilities" => capabilities}] =
             Enum.filter(captured_requests(capture_path), &(&1["method"] == "initialize"))

    refute Map.has_key?(capabilities, "subagents")
  end

  # claude-agent-acp ends a subagents-declaring client's turn before its
  # background subagents report back, so Claude alone omits the capability.
  test "initialize declares subagents for every harness except Claude" do
    for {harness, model, expected} <- [{:claude, "haiku", false}, {:codex, "gpt-old", true}] do
      {adapter, capture_path} = start_adapter(harness: harness)
      assert {:ok, "sess-1"} = Adapter.new_session(adapter, Model.new(model), "/tmp", [], "g")

      assert [%{"method" => "initialize", "clientCapabilities" => capabilities}] =
               Enum.filter(captured_requests(capture_path), &(&1["method"] == "initialize"))

      assert Map.has_key?(capabilities, "subagents") == expected, "#{harness}"
      assert capabilities["fs"] == %{"readTextFile" => false, "writeTextFile" => false}
    end
  end

  test "bounded continuity guidance uses the supported harness channel on new and load" do
    guidance =
      "served guidance\n\n" <>
        "Run `tightbeam transcript --session \"same-key\" --limit 50 --no-notices --format text`. " <>
        "Do not replay or inject earlier messages."

    for {harness, expected} <- [
          {:codex, %{}},
          {:claude,
           %{
             "claudeCode" => %{
               "options" => %{
                 "settings" => %{
                   "claudeMdExcludes" => ["/CLAUDE.md", "/.claude/CLAUDE.md", "/CLAUDE.local.md"]
                 }
               }
             },
             "systemPrompt" => %{
               "type" => "preset",
               "preset" => "claude_code",
               "append" => guidance
             }
           }},
          {:fixture, %{"instructions" => guidance}}
        ] do
      parent = self()

      {adapter, capture_path} =
        start_adapter(
          harness: harness,
          on_guidance: fn sid, rendered ->
            send(parent, {:projected_guidance, harness, sid, rendered})
            :ok
          end
        )

      assert {:ok, "sess-1"} =
               Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], guidance)

      assert {:ok, _pushed_model} =
               Adapter.load_session(
                 adapter,
                 "sess-1",
                 "haiku",
                 "/tmp",
                 [],
                 guidance
               )

      requests = session_requests(capture_path)
      created = Enum.find(requests, &(&1["method"] == "session/new"))
      loaded = Enum.find(requests, &(&1["method"] == "session/load"))

      expected_load =
        if harness == :codex,
          do: Map.put(expected, "developerInstructions", guidance),
          else: expected

      assert created["meta"] == expected
      assert loaded["meta"] == expected_load

      assert_receive {:projected_guidance, ^harness, "sess-1", ^guidance}
      assert_receive {:projected_guidance, ^harness, "sess-1", ^guidance}
    end
  end

  test "a missing Codex developer carrier refuses load before dispatch" do
    {adapter, capture_path} =
      start_adapter(
        harness: :codex,
        on_guidance: fn _sid, _guidance ->
          {:error, {:codex_identity_projection_failed, "snapshot unavailable"}}
        end
      )

    assert {:error, {:codex_identity_projection_failed, "snapshot unavailable"}} =
             Adapter.load_session(adapter, "sess-1", Model.new("haiku"), "/tmp", [], "guidance")

    refute Enum.any?(session_requests(capture_path), &(&1["method"] == "session/load"))
  end

  test "surfaced codex account update reaches the credential callback" do
    owner = self()

    {adapter, _capture_path} =
      start_adapter(
        harness: :codex,
        on_auth_event: &send(owner, {:auth, &1, &2}),
        on_ready: fn -> send(owner, :booted) end
      )

    # The notification below queues behind the boot's handle_continue, so without this
    # barrier the assert_receive budget covers a `node` spawn as well as the dispatch
    # it is actually about.
    assert_ready(adapter, :booted)

    send(
      adapter,
      {:acp_notification, "session/update",
       %{
         "sessionId" => "sess-1",
         "update" => %{
           "sessionUpdate" => "session_info_update",
           "authStatus" => %{"kind" => "none"}
         }
       }}
    )

    assert_receive {:auth, :terminal, %{"authStatus" => %{"kind" => "none"}}}
  end

  # FAIL-BEFORE: against the tree preceding #99 new returned the raw JSON-RPC
  # envelope, which the gateway could only record as an unclassifiable error.
  test "the adapter's -32602 model refusal surfaces on new and canonical reattach" do
    {adapter, _capture} = start_adapter(harness: :codex, fail_mode: "model-invalid-params")

    new_result = Adapter.new_session(adapter, Model.new("gpt-5.1-codex"), "/tmp", [], "guidance")

    assert {:error, %{"code" => -32602, "message" => "Invalid params"}} =
             ErrorDiagnostic.classified(new_result)

    assert %{"reason" => %{"code" => -32602}, "phase" => "model"} = ErrorDiagnostic.of(new_result)

    assert {:error, {:model_apply_failed, %{"code" => -32602, "message" => "Invalid params"}}} =
             ErrorDiagnostic.classified(
               Adapter.load_session(
                 adapter,
                 "sess-1",
                 Model.new("gpt-5.1-codex"),
                 "/tmp",
                 [],
                 "guidance"
               )
             )

    refute Adapter.knows_session?(adapter, "sess-1")
  end

  test "Cursor retries its verified ACP alias and does not send a separate effort option" do
    {adapter, capture} = start_adapter(harness: :cursor, fail_mode: "cursor-auto-alias")

    assert {:ok, "sess-1"} =
             Adapter.new_session(
               adapter,
               Model.new("auto", effort: "medium"),
               "/tmp",
               [],
               "guidance"
             )

    requests = captured_requests(capture)

    assert ["auto", "auto-smart[optimize_for=balanced]"] ==
             requests
             |> Enum.filter(
               &(&1["method"] == "session/set_config_option" and &1["configId"] == "model")
             )
             |> Enum.map(& &1["value"])

    refute Enum.any?(
             requests,
             &(&1["method"] == "session/set_config_option" and &1["configId"] == "effort")
           )
  end

  test "Cursor resolves a bare ref to the closed wire enum through the option name" do
    {adapter, capture} = start_adapter(harness: :cursor, fail_mode: "cursor-wire-enum")

    assert {:ok, "sess-1"} =
             Adapter.new_session(
               adapter,
               Model.new("composer-2.5"),
               "/tmp",
               [],
               "guidance"
             )

    model_writes =
      captured_requests(capture)
      |> Enum.filter(&(&1["method"] == "session/set_config_option" and &1["configId"] == "model"))
      |> Enum.map(& &1["value"])

    # Canonical first (the architecture's rule), then the name-paired wire value.
    assert model_writes == ["composer-2.5", "composer-2.5[fast=true]"]
  end

  test "Cursor strict in-place switch resolves the wire value by option name" do
    {adapter, capture} = start_adapter(harness: :cursor, fail_mode: "cursor-wire-enum")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("auto"), "/tmp", [], "guidance")

    assert {:ok, prior_model} = Adapter.current_model(adapter, "sess-1")

    assert {:ok, _model} =
             Adapter.apply_model_strict(
               adapter,
               "sess-1",
               Model.new("composer-2.5"),
               prior_model
             )

    strict_writes =
      captured_requests(capture)
      |> Enum.filter(&(&1["method"] == "session/set_config_option" and &1["configId"] == "model"))
      |> Enum.map(& &1["value"])
      |> Enum.drop_while(&(&1 != "composer-2.5"))

    assert strict_writes == ["composer-2.5", "composer-2.5[fast=true]"]
  end

  test "Cursor resident switch accepts a newly offered decorated wire option" do
    {adapter, capture} = start_adapter(harness: :cursor, fail_mode: "cursor-wire-enum")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("auto"), "/tmp", [], "guidance")

    requested = Model.new("horizon-8")

    assert {:ok, "sess-1"} =
             Adapter.switch_model_session(adapter, "sess-1", requested, "/tmp", [], "guidance")

    assert {:ok, ^requested} = Adapter.current_model(adapter, "sess-1")

    assert ["horizon-8", "horizon-8[fast=true]"] ==
             capture
             |> captured_requests()
             |> Enum.filter(
               &(&1["method"] == "session/set_config_option" and &1["configId"] == "model")
             )
             |> Enum.map(& &1["value"])
             |> Enum.drop_while(&(&1 != "horizon-8"))

    refute Enum.any?(captured_requests(capture), &(&1["method"] == "session/fork"))
  end

  test "Cursor refuses a ref no wire option is named for" do
    {adapter, capture} = start_adapter(harness: :cursor, fail_mode: "cursor-wire-enum")

    candidate =
      Adapter.new_candidate_session(
        adapter,
        Model.new("composer-2.5-fast"),
        "/tmp",
        [],
        "guidance"
      )

    assert {:error,
            {:session_prepare_failed, %{"code" => -32602, "message" => "Invalid params"},
             "sess-1", _teardown}} =
             ErrorDiagnostic.classified(candidate)

    assert %{"value" => "composer-2.5-fast", "reason" => %{"code" => -32602}} =
             ErrorDiagnostic.of(candidate)

    model_writes =
      captured_requests(capture)
      |> Enum.filter(&(&1["method"] == "session/set_config_option" and &1["configId"] == "model"))
      |> Enum.map(& &1["value"])

    # Only the canonical ref is ever sent: no option is named for it, so no
    # wire candidate exists and no invented decoration is guessed at.
    assert model_writes == ["composer-2.5-fast"]
  end

  test "Cursor verifies a newly offered public model through its live decorated wire option" do
    {adapter, capture} = start_adapter(harness: :cursor, fail_mode: "cursor-wire-enum")
    requested = Model.new("horizon-8")

    assert {:ok, "sess-1"} =
             Adapter.new_candidate_session(adapter, requested, "/tmp", [], "guidance")

    assert {:ok, ^requested} = Adapter.current_model(adapter, "sess-1")

    assert ["horizon-8", "horizon-8[fast=true]"] ==
             capture
             |> captured_requests()
             |> Enum.filter(
               &(&1["method"] == "session/set_config_option" and &1["configId"] == "model")
             )
             |> Enum.map(& &1["value"])
  end

  test "a rejected candidate reports verified teardown" do
    {adapter, capture_path} = start_adapter(harness: :codex, fail_mode: "model-invalid-params")

    assert {:error,
            {:session_prepare_failed, %{"code" => -32602, "message" => "Invalid params"},
             "sess-1", %{status: "verified", reason: nil}}} =
             ErrorDiagnostic.classified(
               Adapter.new_candidate_session(
                 adapter,
                 Model.new("gpt-5.1-codex"),
                 "/tmp",
                 [],
                 "guidance"
               )
             )

    assert Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/close" and
               request["sessionId"] == "sess-1"
           end)
  end

  test "a candidate reports the model selected by the harness even when it differs" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "model-success-different")

    assert {:ok, "sess-1"} =
             Adapter.new_candidate_session(
               adapter,
               Model.new("claude-opus-5-5"),
               "/tmp",
               [],
               "guidance"
             )

    assert {:ok, %Model{family: "claude-sonnet-5"}} = Adapter.current_model(adapter, "sess-1")

    refute Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-1"
           end)

    assert Adapter.knows_session?(adapter, "sess-1")
  end

  test "a Claude Opus 5.5 high candidate verifies the client's Opus 5.5 alias" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "canonical-opus55-alias")

    requested = Model.new("claude-opus-5-5", context: "1m", effort: "high")

    assert {:ok, "sess-1"} =
             Adapter.new_candidate_session(adapter, requested, "/tmp", [], "guidance")

    assert {:ok, %Model{family: "claude-opus-5-5", context: "1m", effort: "high"}} =
             Adapter.current_model(adapter, "sess-1")

    assert "Opus (1M context)" = Adapter.current_model_label(adapter, "sess-1")

    writes =
      captured_requests(capture_path)
      |> Enum.filter(&(&1["method"] == "session/set_config_option"))

    assert Enum.map(writes, &{&1["configId"], &1["value"]}) ==
             [{"model", "claude-opus-5-5[1m]"}, {"effort", "high"}]

    refute Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-1"
           end)
  end

  test "a Claude candidate records the selected context when none was requested" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "default-context-variant")

    assert {:ok, "sess-1"} =
             Adapter.new_candidate_session(
               adapter,
               Model.new("claude-fable-5"),
               "/tmp",
               [],
               "guidance"
             )

    assert {:ok, %Model{family: "claude-fable-5", context: "1m"}} =
             Adapter.current_model(adapter, "sess-1")

    assert Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/set_config_option" and
               request["configId"] == "model" and request["value"] == "claude-fable-5"
           end)

    refute Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-1"
           end)
  end

  test "a resident switch records the context selected by the harness" do
    {adapter, capture_path} =
      start_adapter(harness: :codex, fail_mode: "resident-default-context-variant")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("gpt-5.6-sol"), "/tmp", [], "guidance")

    assert {:ok, "sess-1"} =
             Adapter.switch_model_session(
               adapter,
               "sess-1",
               Model.new("orbit-9"),
               "/tmp",
               [],
               "guidance"
             )

    assert {:ok, %Model{family: "orbit-9", context: "1m"}} =
             Adapter.current_model(adapter, "sess-1")

    assert Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/set_config_option" and
               request["configId"] == "model" and request["value"] == "orbit-9"
           end)

    refute Enum.any?(captured_requests(capture_path), &(&1["method"] == "session/fork"))
  end

  test "a fork reports the final model and effort returned by the harness" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "future-alias-fork-effort-drift")

    requested = Model.new("claude-nova-7-3", context: "1m", effort: "high")

    assert {:ok, "sess-1"} =
             Adapter.new_candidate_session(adapter, requested, "/tmp", [], "guidance")

    assert {:ok, _turn} = Adapter.prompt(adapter, "sess-1", "persist this conversation")

    result = Adapter.switch_model_session(adapter, "sess-1", requested, "/tmp", [], "guidance")

    assert {:ok, "sess-fork-1"} = result

    assert {:ok, %Model{family: "claude-opus-4-8", context: "1m"}} =
             Adapter.current_model(adapter, "sess-fork-1")

    assert {:ok, %Model{family: "claude-nova-7-3", context: "1m", effort: "high"}} =
             Adapter.current_model(adapter, "sess-1")

    refute Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-fork-1"
           end)
  end

  test "an opaque Claude alias reports its context without requiring a matching request" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "canonical-opus55-alias")

    assert {:ok, "sess-1"} =
             Adapter.new_candidate_session(
               adapter,
               Model.new("claude-opus-5-5"),
               "/tmp",
               [],
               "guidance"
             )

    assert {:ok, %Model{family: "claude-opus-5-5", context: "1m"}} =
             Adapter.current_model(adapter, "sess-1")

    assert Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/set_config_option" and
               request["configId"] == "model" and request["value"] == "claude-opus-5-5"
           end)

    refute Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-1"
           end)
  end

  test "Claude new, load, and fork keep the context selected by the harness" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "canonical-opus55-alias")

    requested = Model.new("claude-opus-5-5")
    selected = Model.new("claude-opus-5-5", context: "1m", effort: "default")

    assert {:ok, "sess-1"} = Adapter.new_session(adapter, requested, "/tmp", [], "guidance")
    assert {:ok, ^selected} = Adapter.current_model(adapter, "sess-1")

    assert {:ok, ^selected} =
             Adapter.load_session(adapter, "sess-1", requested, "/tmp", [], "guidance")

    assert {:ok, _turn} = Adapter.prompt(adapter, "sess-1", "persist this conversation")

    assert {:ok, "sess-fork-1"} =
             Adapter.switch_model_session(adapter, "sess-1", requested, "/tmp", [], "guidance")

    assert {:ok, ^selected} = Adapter.current_model(adapter, "sess-fork-1")

    requests =
      captured_requests(capture_path)
      |> Enum.filter(&(&1["method"] in ["session/new", "session/load", "session/fork"]))

    assert Enum.map(requests, & &1["method"]) ==
             ["session/new", "session/load", "session/fork", "session/load"]

    assert Enum.at(requests, 3)["sessionId"] == "sess-fork-1"

    for request <- requests do
      assert get_in(request, ["meta", "claudeCode", "options", "settings"]) == %{
               "claudeMdExcludes" => ["/CLAUDE.md", "/.claude/CLAUDE.md", "/CLAUDE.local.md"]
             }

      assert get_in(request, ["meta", "systemPrompt", "append"]) == "guidance"
    end

    model_writes =
      captured_requests(capture_path)
      |> Enum.filter(&(&1["method"] == "session/set_config_option" and &1["configId"] == "model"))

    assert Enum.map(model_writes, & &1["value"]) ==
             ["claude-opus-5-5", "claude-opus-5-5", "claude-opus-5-5"]
  end

  test "Claude new, load, and fork report no context when the selected option has none" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "selected-context-absent")

    requested = Model.new("claude-opus-5-5", context: "1m")
    selected = Model.new("claude-opus-5-5", effort: "default")

    assert {:ok, "sess-1"} = Adapter.new_session(adapter, requested, "/tmp", [], "guidance")
    assert {:ok, ^selected} = Adapter.current_model(adapter, "sess-1")

    assert {:ok, ^selected} =
             Adapter.load_session(adapter, "sess-1", requested, "/tmp", [], "guidance")

    assert {:ok, _turn} = Adapter.prompt(adapter, "sess-1", "persist this conversation")

    assert {:ok, "sess-fork-1"} =
             Adapter.switch_model_session(adapter, "sess-1", requested, "/tmp", [], "guidance")

    assert {:ok, ^selected} = Adapter.current_model(adapter, "sess-fork-1")

    model_writes =
      captured_requests(capture_path)
      |> Enum.filter(&(&1["method"] == "session/set_config_option" and &1["configId"] == "model"))

    assert Enum.map(model_writes, & &1["value"]) ==
             ["claude-opus-5-5[1m]", "claude-opus-5-5[1m]", "claude-opus-5-5[1m]"]
  end

  test "a resident switch reports no context when the selected option has none" do
    {adapter, capture_path} =
      start_adapter(harness: :codex, fail_mode: "selected-context-absent")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("gpt-5.6-sol"), "/tmp", [], "guidance")

    assert {:ok, "sess-1"} =
             Adapter.switch_model_session(
               adapter,
               "sess-1",
               Model.new("orbit-9", context: "1m"),
               "/tmp",
               [],
               "guidance"
             )

    assert {:ok, %Model{family: "orbit-9", context: nil}} =
             Adapter.current_model(adapter, "sess-1")

    assert Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/set_config_option" and
               request["configId"] == "model" and request["value"] == "orbit-9[1m]"
           end)
  end

  test "an unseen offered Claude model verifies across harnesses and after a same-harness fork" do
    {adapter, capture_path} = start_adapter(harness: :claude, fail_mode: "future-alias")
    requested = Model.new("claude-nova-7-3", context: "1m", effort: "high")

    assert {:ok, "sess-1"} =
             Adapter.new_candidate_session(adapter, requested, "/tmp", [], "guidance")

    assert {:ok, %Model{family: "claude-nova-7-3", context: "1m", effort: "high"}} =
             Adapter.current_model(adapter, "sess-1")

    assert {:ok, offered} = Adapter.switchable_models(adapter, "sess-1")
    assert Model.new("claude-nova-7-3", context: "1m") in offered
    assert {:ok, _turn} = Adapter.prompt(adapter, "sess-1", "persist this conversation")

    assert {:ok, "sess-fork-1"} =
             Adapter.switch_model_session(adapter, "sess-1", requested, "/tmp", [], "guidance")

    assert {:ok, %Model{family: "claude-nova-7-3", context: "1m", effort: "high"}} =
             Adapter.current_model(adapter, "sess-fork-1")

    assert Enum.count(captured_requests(capture_path), fn request ->
             request["method"] == "session/set_config_option" and
               request["configId"] == "model" and request["value"] == "claude-nova-7-3[1m]"
           end) == 2
  end

  test "an unseen offered Codex model verifies as a cross-harness candidate" do
    {adapter, capture_path} = start_adapter(harness: :codex)
    requested = Model.new("orbit-9", effort: "high")

    assert {:ok, "sess-1"} =
             Adapter.new_candidate_session(adapter, requested, "/tmp", [], "guidance")

    assert {:ok, ^requested} = Adapter.current_model(adapter, "sess-1")
    assert {:ok, offered} = Adapter.switchable_models(adapter, "sess-1")
    assert Model.new("orbit-9") in offered

    assert Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/set_config_option" and
               request["configId"] == "model" and request["value"] == "orbit-9"
           end)
  end

  test "an unseen alias verifies when its version is in the offered name" do
    {adapter, _capture_path} = start_adapter(harness: :claude, fail_mode: "future-name-only")
    requested = Model.new("claude-nova-7-3", context: "1m")

    assert {:ok, "sess-1"} =
             Adapter.new_candidate_session(adapter, requested, "/tmp", [], "guidance")

    assert {:ok, %Model{family: "claude-nova-7-3", context: "1m"}} =
             Adapter.current_model(adapter, "sess-1")
  end

  test "an unseen alias naming a different version is reported as selected" do
    {adapter, capture_path} = start_adapter(harness: :claude, fail_mode: "future-alias-drift")

    assert {:ok, "sess-1"} =
             Adapter.new_candidate_session(
               adapter,
               Model.new("claude-nova-7-3", context: "1m"),
               "/tmp",
               [],
               "guidance"
             )

    assert {:ok, %Model{family: "claude-nova-7-2", context: "1m"}} =
             Adapter.current_model(adapter, "sess-1")

    refute Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-1"
           end)
  end

  test "a candidate accepts the client's concrete effort when the request omitted effort" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "candidate-concrete-default-effort")

    assert {:ok, "sess-1"} =
             Adapter.new_candidate_session(
               adapter,
               Model.new("claude-opus-5-5"),
               "/tmp",
               [],
               "guidance"
             )

    assert {:ok, %Model{family: "claude-opus-5-5", effort: "medium", context: nil}} =
             Adapter.current_model(adapter, "sess-1")

    refute Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/set_config_option" and request["configId"] == "effort"
           end)

    refute Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-1"
           end)
  end

  test "a candidate reports a concrete effort that differs from an explicit request" do
    {adapter, capture_path} =
      start_adapter(harness: :claude, fail_mode: "candidate-concrete-default-effort")

    assert {:ok, "sess-1"} =
             Adapter.new_candidate_session(
               adapter,
               Model.new("claude-opus-5-5", effort: "high"),
               "/tmp",
               [],
               "guidance"
             )

    assert Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/set_config_option" and
               request["configId"] == "effort" and request["value"] == "high"
           end)

    assert {:ok, %Model{family: "claude-opus-5-5", effort: "medium"}} =
             Adapter.current_model(adapter, "sess-1")

    refute Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-1"
           end)

    assert Adapter.knows_session?(adapter, "sess-1")
  end

  test "strict apply returns an unknown runtime outcome when the adapter exits" do
    adapter = spawn(fn -> :ok end)
    ref = Process.monitor(adapter)
    assert_receive {:DOWN, ^ref, :process, ^adapter, _reason}

    assert {:error, {:runtime_config_unknown, {:adapter_unavailable, :noproc}}} =
             Adapter.apply_model_strict(
               adapter,
               "sess-1",
               Model.new("gpt-new", effort: "high"),
               Model.new("gpt-old", effort: "medium")
             )
  end

  test "strict apply does not retry an invalid-params model refusal" do
    {adapter, capture_path} =
      start_adapter(harness: :codex, fail_mode: "model-invalid-params")

    assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
    assert {:ok, prior_model} = Adapter.current_model(adapter, "sess-1")

    strict =
      Adapter.apply_model_strict(
        adapter,
        "sess-1",
        Model.new("gpt-5.1-codex"),
        prior_model
      )

    assert {:error, %{"code" => -32602, "message" => "Invalid params"}} =
             ErrorDiagnostic.classified(strict)

    assert %{"reason" => %{"code" => -32602}, "value" => "gpt-5.1-codex"} =
             ErrorDiagnostic.of(strict)

    refute Map.has_key?(ErrorDiagnostic.of(strict), "attempts")

    model_writes =
      captured_requests(capture_path)
      |> Enum.filter(&(&1["method"] == "session/set_config_option" and &1["configId"] == "model"))

    assert length(model_writes) == 1
  end

  test "new and canonical reattach surface model apply failures" do
    {adapter, _capture} = start_adapter(harness: :claude, fail_mode: "model-refusal")

    new_result = Adapter.new_session(adapter, Model.new("fable"), "/tmp", [], "guidance")

    assert {:error, %{"message" => "Invalid value for config option model"}} =
             ErrorDiagnostic.classified(new_result)

    assert %{"phase" => "model", "value" => "fable", "reason" => %{"code" => -32000}} =
             ErrorDiagnostic.of(new_result)

    load_result =
      Adapter.load_session(adapter, "sess-1", Model.new("fable"), "/tmp", [], "guidance")

    assert {:error,
            {:model_apply_failed, %{"message" => "Invalid value for config option model"}}} =
             ErrorDiagnostic.classified(load_result)

    assert %{"phase" => "model", "value" => "fable"} = ErrorDiagnostic.of(load_result)

    refute Adapter.knows_session?(adapter, "sess-1")

    {codex, _capture} = start_adapter(harness: :codex)

    assert {:ok, %Model{family: "gpt-old", effort: "medium"}} =
             Adapter.load_session(
               codex,
               "sess-1",
               Model.new("gpt-old", effort: "medium"),
               "/tmp",
               [],
               "guidance"
             )

    assert :ok = Adapter.apply_model(codex, "sess-1", Model.new("gpt-old", effort: "medium"))

    assert {:ok, %Model{family: "gpt-new", effort: "high"}} =
             Adapter.apply_model_strict(
               codex,
               "sess-1",
               Model.new("gpt-new", effort: "high"),
               Model.new("gpt-old", effort: "medium")
             )
  end

  test "strict apply sends the named model despite a stale prior-model hint" do
    {adapter, capture_path} = start_adapter(harness: :codex)

    assert {:ok, "sess-1"} =
             Adapter.new_session(
               adapter,
               Model.new("gpt-old", effort: "medium"),
               "/tmp",
               [],
               "guidance"
             )

    assert {:ok, %Model{family: "gpt-new", effort: "high"}} =
             Adapter.apply_model_strict(
               adapter,
               "sess-1",
               Model.new("gpt-new", effort: "high"),
               Model.new("gpt-old", effort: "medium")
             )

    assert {:ok, %Model{family: "gpt-late"}} =
             Adapter.apply_model_strict(
               adapter,
               "sess-1",
               Model.new("gpt-late"),
               Model.new("gpt-old", effort: "medium")
             )

    assert Adapter.knows_session?(adapter, "sess-1")
    assert {:ok, %Model{family: "gpt-late"}} = Adapter.current_model(adapter, "sess-1")

    model_writes =
      captured_requests(capture_path)
      |> Enum.filter(&(&1["method"] == "session/set_config_option" and &1["configId"] == "model"))
      |> Enum.map(& &1["value"])

    assert model_writes == ["gpt-old", "gpt-new", "gpt-late"]
  end

  test "strict apply reports the returned effort even when it differs from the request" do
    {adapter, capture_path} =
      start_adapter(harness: :codex, fail_mode: "strict-partial-apply")

    assert {:ok, "sess-1"} =
             Adapter.new_session(
               adapter,
               Model.new("gpt-old", effort: "medium"),
               "/tmp",
               [],
               "guidance"
             )

    partial =
      Adapter.apply_model_strict(
        adapter,
        "sess-1",
        Model.new("gpt-new", effort: "high"),
        Model.new("gpt-old", effort: "medium")
      )

    assert {:ok, %Model{family: "gpt-new", effort: "medium"}} = partial
    assert Adapter.knows_session?(adapter, "sess-1")

    assert {:ok, %Model{family: "gpt-new", effort: "medium"}} =
             Adapter.current_model(adapter, "sess-1")

    assert {:ok, %Model{family: "gpt-old", effort: "medium"}} =
             Adapter.load_session(
               adapter,
               "sess-1",
               Model.new("gpt-old", effort: "medium"),
               "/tmp",
               [],
               "guidance"
             )

    assert Adapter.knows_session?(adapter, "sess-1")

    assert {:ok, %Model{family: "gpt-old", effort: "medium"}} =
             Adapter.current_model(adapter, "sess-1")

    recovery_requests =
      captured_requests(capture_path)
      |> Enum.filter(fn request ->
        request["method"] == "session/load" or
          request["method"] == "session/set_config_option"
      end)
      |> Enum.map(&{&1["method"], &1["configId"], &1["value"]})

    assert recovery_requests == [
             {"session/set_config_option", "model", "gpt-old"},
             {"session/set_config_option", "reasoning_effort", "medium"},
             {"session/set_config_option", "model", "gpt-new"},
             {"session/set_config_option", "reasoning_effort", "high"},
             {"session/load", nil, nil},
             {"session/set_config_option", "model", "gpt-old"},
             {"session/set_config_option", "reasoning_effort", "medium"}
           ]
  end

  test "a strict apply keeps an effort refusal beside a model that did not read back" do
    {adapter, capture_path} =
      start_adapter(harness: :codex, fail_mode: "strict-model-unconfirmed-effort-refused")

    assert {:ok, "sess-1"} =
             Adapter.new_session(
               adapter,
               Model.new("gpt-old", effort: "medium"),
               "/tmp",
               [],
               "guidance"
             )

    partial =
      Adapter.apply_model_strict(
        adapter,
        "sess-1",
        Model.new("gpt-new", effort: "high"),
        Model.new("gpt-old", effort: "medium")
      )

    assert {:error, %{"code" => -32000, "message" => "effort refused"}} =
             ErrorDiagnostic.classified(partial)

    assert %{
             "kind" => "jsonrpc_error",
             "phase" => "effort",
             "configId" => "reasoning_effort",
             "value" => "high",
             "reason" => %{"data" => %{"detail" => "not offered"}}
           } = ErrorDiagnostic.of(partial)

    strict_writes =
      captured_requests(capture_path)
      |> Enum.filter(&(&1["method"] == "session/set_config_option"))
      |> Enum.map(&{&1["configId"], &1["value"]})
      |> Enum.drop(2)

    assert strict_writes == [{"model", "gpt-new"}, {"reasoning_effort", "high"}]
  end

  test "a hung strict effort request returns inside the outer budget and cleans up its late reply" do
    {adapter, _capture_path} = start_adapter(harness: :codex, fail_mode: "strict-effort-hang")

    assert {:ok, "sess-1"} =
             Adapter.new_session(
               adapter,
               Model.new("gpt-old", effort: "medium"),
               "/tmp",
               [],
               "guidance"
             )

    started = System.monotonic_time(:millisecond)

    deadline = System.monotonic_time(:millisecond) + 50

    hung =
      GenServer.call(
        adapter,
        {:apply_model_strict, "sess-1", Model.new("gpt-new", effort: "high"),
         Model.new("gpt-old", effort: "medium"), deadline},
        30_000
      )

    assert {:error, :timeout} = ErrorDiagnostic.classified(hung)

    assert %{"kind" => "timeout", "phase" => "effort", "configId" => "reasoning_effort"} =
             ErrorDiagnostic.of(hung)

    assert System.monotonic_time(:millisecond) - started < 1_000
    refute Adapter.knows_session?(adapter, "sess-1")
    assert {:error, :model_readback_unavailable} = Adapter.current_model(adapter, "sess-1")

    Process.sleep(250)
    assert Process.alive?(adapter)
    assert :sys.get_state(Adapter.conn(adapter)).pending == %{}
  end

  @tag timeout: 35_000
  test "strict apply accepts a bare-model reply after the former inner bound and retains residency" do
    {adapter, _capture_path} = start_adapter(harness: :codex, fail_mode: "slow-strict-success")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("gpt-old"), "/tmp", [], "guidance")

    assert {:ok, prior_model} = Adapter.current_model(adapter, "sess-1")

    assert {:ok, %Model{family: "gpt-new", effort: "medium"}} =
             Adapter.apply_model_strict(adapter, "sess-1", Model.new("gpt-new"), prior_model)

    assert Adapter.knows_session?(adapter, "sess-1")

    assert {:ok, %Model{family: "gpt-new", effort: "medium"}} =
             Adapter.current_model(adapter, "sess-1")
  end

  # Queue time on the same session still spends the strict operation budget.
  test "strict apply queue time spends the caller-owned operation budget" do
    {adapter, capture_path} =
      start_adapter(harness: :codex, fail_mode: "slow-apply-before-strict")

    assert {:ok, "sess-1"} =
             Adapter.new_session(
               adapter,
               Model.new("gpt-old", effort: "medium"),
               "/tmp",
               [],
               "guidance"
             )

    blocker =
      Task.async(fn ->
        Adapter.apply_model_for_turn(adapter, "sess-1", Model.new("gpt-blocking"))
      end)

    assert_request_captured(capture_path, "model", "gpt-blocking")

    strict =
      Task.async(fn ->
        Adapter.apply_model_strict(
          adapter,
          "sess-1",
          Model.new("gpt-new", effort: "high"),
          Model.new("gpt-old", effort: "medium")
        )
      end)

    assert {:error, :model_transport_failure} = Task.await(strict, 33_000)
    assert :ok = Task.await(blocker, 33_000)

    refute Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/set_config_option" and
               request["configId"] == "model" and request["value"] == "gpt-new"
           end)
  end

  test "a failed ordinary apply also forfeits cached residency" do
    {adapter, _capture_path} =
      start_adapter(harness: :codex, fail_mode: "apply-effort-failure")

    assert {:ok, "sess-1"} =
             Adapter.new_session(
               adapter,
               Model.new("gpt-old", effort: "medium"),
               "/tmp",
               [],
               "guidance"
             )

    applied = Adapter.apply_model(adapter, "sess-1", Model.new("gpt-new", effort: "high"))
    assert {:error, %{"message" => "effort refused"}} = ErrorDiagnostic.classified(applied)

    assert %{"phase" => "effort", "value" => "high", "reason" => %{"code" => -32000}} =
             ErrorDiagnostic.of(applied)

    refute Adapter.knows_session?(adapter, "sess-1")
    assert {:error, :model_readback_unavailable} = Adapter.current_model(adapter, "sess-1")

    assert {:ok, %Model{family: "gpt-old", effort: "medium"}} =
             Adapter.load_session(
               adapter,
               "sess-1",
               Model.new("gpt-old", effort: "medium"),
               "/tmp",
               [],
               "guidance"
             )
  end

  test "structured compaction is not silently claimed end-to-end" do
    claude_boundary = %{"sessionUpdate" => "compact_boundary"}

    codex_boundary = %{
      "sessionUpdate" => "session_info_update",
      "_meta" => %{"codex" => %{"contextCompaction" => %{}}}
    }

    assert Adapter.progress_status(claude_boundary) == :skip
    assert Adapter.progress_status(codex_boundary) == :skip

    for {harness, boundary} <- [
          {Tightbeam.Harness.Claude, claude_boundary},
          {Tightbeam.Harness.Codex, codex_boundary}
        ] do
      assert harness.classify_auth_event(boundary) == :unknown
      assert harness.classify_subagent_event(boundary) == :skip
    end
  end

  test "codex account updates preserve terminal parity through the credential path" do
    owner = self()

    {:ok, park_receiver} =
      Tightbeam.CredentialParkTestReceiver.start_link(fn :openai ->
        send(owner, :parked)
        :ok
      end)

    base =
      Path.join(
        System.tmp_dir!(),
        "tb-auth-parity-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(base) end)

    {:ok, credentials} =
      Tightbeam.Credentials.start_link(
        name: nil,
        base_dir: base,
        machine: "testhost",
        park_edge: Tightbeam.CommandEdge.request_to(park_receiver)
      )

    on_auth_event = fn
      :terminal, event ->
        Tightbeam.Credentials.mark_terminal(
          :openai,
          event,
          credentials
        )

      _classification, _event ->
        :ok
    end

    {adapter, _capture_path} =
      start_adapter(
        harness: :codex,
        on_auth_event: on_auth_event,
        on_ready: fn -> send(owner, :booted) end
      )

    # The refute below needs this barrier more than any assert_receive does. Both
    # notifications queue behind the boot's handle_continue, and a boot outlasting
    # the 100ms refute window meant the transient event had not been PROCESSED
    # when the window closed — so the test passed whether or not a transient
    # account update wrongly parked the credential.
    assert_ready(adapter, :booted)

    send(
      adapter,
      {:acp_notification, "_auth/status_update", %{"authStatus" => %{"kind" => "account"}}}
    )

    refute_receive :parked

    send(
      adapter,
      {:acp_notification, "_auth/status_update", %{"authStatus" => %{"kind" => "none"}}}
    )

    assert_receive :parked
  end

  test "placement auth callback does not block the adapter on credential terminal handling" do
    owner = self()

    base =
      Path.join(
        System.tmp_dir!(),
        "tb-auth-callback-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(base) end)
    File.mkdir_p!(base)

    db = :"auth_callback_db_#{System.unique_integer([:positive])}"
    start_supervised!({Tightbeam.DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    Tightbeam.Archetypes.load!(base)
    Tightbeam.Rails.load!(base)

    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})
    {:ok, adapter_slot} = Agent.start_link(fn -> nil end)

    {:ok, park_receiver} =
      Tightbeam.CredentialParkTestReceiver.start_link(fn :openai ->
        adapter = Agent.get(adapter_slot, & &1)
        _ = Adapter.knows_session?(adapter, "missing")
        send(owner, :parked)
        :ok
      end)

    credential_owner = Tightbeam.Credentials.server("testhost")
    home = Tightbeam.Homes.home_path(base, "testhost", :codex)
    metadata_dir = Path.join(home, ".tightbeam")
    File.mkdir_p!(metadata_dir)

    File.write!(
      Path.join(metadata_dir, "credential.json"),
      JSON.encode!(%{
        "provider" => "openai",
        "onboarded" => true,
        "terminal" => false,
        "kind" => "subscription",
        "expires_at" => nil
      })
    )

    start_supervised!(
      {Tightbeam.Credentials,
       name: credential_owner,
       base_dir: base,
       machine: "testhost",
       park_edge: Tightbeam.CommandEdge.request_to(park_receiver)}
    )

    placement_opts =
      Tightbeam.Placement.adapter_opts!(
        %{
          base_dir: base,
          db: db,
          cwd: "/tmp",
          cli_bin: Path.join(base, "bin"),
          credential_kind: :subscription
        },
        {:codex, "default", "testhost"}
      )

    {adapter, _capture_path} =
      start_adapter(
        harness: :codex,
        on_auth_event: placement_opts[:on_auth_event],
        on_ready: fn -> send(owner, :booted) end
      )

    Agent.update(adapter_slot, fn nil -> adapter end)
    assert_ready(adapter, :booted)
    monitor = Process.monitor(adapter)

    send(
      adapter,
      {:acp_notification, "_auth/status_update", %{"authStatus" => %{"kind" => "none"}}}
    )

    receive do
      :parked ->
        :ok

      {:DOWN, ^monitor, :process, ^adapter, reason} ->
        flunk("adapter died while handling the auth event: #{inspect(reason)}")
    end

    Process.demonitor(monitor, [:flush])

    assert {:needs_onboarding, :revoked} =
             Tightbeam.Credentials.status(:openai, credential_owner)

    assert Process.alive?(adapter)
  end

  test "Claude subscription none does not probe or revoke after onboarding and restart" do
    owner = self()

    base =
      Path.join(System.tmp_dir!(), "tb-claude-auth-confirm-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(base) end)
    home = Tightbeam.Homes.home_path(base, "testhost", :claude)
    metadata_path = Path.join([home, ".tightbeam", "credential.json"])
    db = String.to_atom("claude_auth_confirm_db_#{System.unique_integer([:positive])}")
    start_supervised!({Tightbeam.DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)
    Tightbeam.Archetypes.load!(base)
    Tightbeam.Rails.load!(base)
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})

    # The real adapter can emit this envelope without a subscriptionType.
    sh = fn argv ->
      send(owner, {:unexpected_vendor_command, argv})
      {"", 1}
    end

    park_receiver =
      start_supervised!(
        {Tightbeam.CredentialParkTestReceiver,
         fn :anthropic ->
           send(owner, :claude_credential_parked)
           :ok
         end}
      )

    credential_owner = Tightbeam.Credentials.server("testhost")

    start_supervised!(
      {Tightbeam.Credentials,
       name: credential_owner,
       base_dir: base,
       machine: "testhost",
       sh: sh,
       park_edge: Tightbeam.CommandEdge.request_to(park_receiver)}
    )

    {:ok, staging, lease} = Tightbeam.Credentials.begin_onboard(:anthropic, credential_owner)

    File.write!(
      Path.join(staging, ".credentials.json"),
      JSON.encode!(%{
        "claudeAiOauth" => %{
          "accessToken" => "subscription-access-fixture",
          "refreshToken" => "refresh-token-fixture",
          "expiresAt" => 4_102_444_800_000
        }
      })
    )

    assert :ok =
             Tightbeam.Credentials.finish_onboard(
               :anthropic,
               :subscription,
               lease,
               credential_owner
             )

    placement_opts =
      Tightbeam.Placement.adapter_opts!(
        %{
          base_dir: base,
          db: db,
          cwd: "/tmp",
          cli_bin: Path.join(base, "bin"),
          credential_kind: :subscription,
          sh: sh
        },
        {:claude, "default", "testhost"}
      )

    {adapter, _} =
      start_adapter(
        harness: :claude,
        on_auth_event: placement_opts[:on_auth_event],
        on_ready: fn -> send(owner, :claude_adapter_booted) end
      )

    assert_ready(adapter, :claude_adapter_booted)
    none = %{"authStatus" => %{"kind" => "none", "label" => "Not logged in"}}

    for _ <- 1..2 do
      send(adapter, {:acp_notification, "_auth/status_update", none})
      _ = :sys.get_state(adapter)
      assert Tightbeam.Credentials.status(:anthropic, credential_owner) == :onboarded
    end

    # Age/timing and one-shot allowances cannot make a restart revoke a good login.
    metadata = metadata_path |> File.read!() |> JSON.decode!()
    File.write!(metadata_path, JSON.encode!(Map.put(metadata, "onboarded_at_ms", 1)))
    connection = :sys.get_state(adapter).conn
    adapter_monitor = Process.monitor(adapter)
    Adapter.request_close(adapter)
    assert_receive {:DOWN, ^adapter_monitor, :process, ^adapter, :normal}
    GenServer.stop(connection)

    {restarted, _} =
      start_adapter(
        harness: :claude,
        on_auth_event: placement_opts[:on_auth_event],
        on_ready: fn -> send(owner, :claude_adapter_restarted) end
      )

    assert_ready(restarted, :claude_adapter_restarted)
    send(restarted, {:acp_notification, "_auth/status_update", none})
    _ = :sys.get_state(restarted)
    assert Tightbeam.Credentials.status(:anthropic, credential_owner) == :onboarded
    refute_receive {:unexpected_vendor_command, _}
    refute_received :claude_credential_parked

    assert {:ok, [[0]]} =
             Tightbeam.DB.query(
               db,
               "SELECT COUNT(*) FROM harness_health_observations WHERE failureClass='auth-dead'"
             )

    assert Process.alive?(restarted)
  end

  test "session updates reach the subagent marker callback with harness session identity" do
    owner = self()

    {adapter, _capture_path} =
      start_adapter(
        on_subagent_event: &send(owner, {:subagent, &1, &2}),
        on_ready: fn -> send(owner, :booted) end
      )

    # Without this the 1s budget below covers a `node` spawn as well as the
    # dispatch it is about — the shape #83 collected on the 4-core runner.
    assert_ready(adapter, :booted)

    update = %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "call-1",
      "_meta" => %{"claudeCode" => %{"toolName" => "Agent"}}
    }

    send(
      adapter,
      {:acp_notification, "session/update", %{"sessionId" => "sess-1", "update" => update}}
    )

    assert_receive {:subagent, "sess-1", ^update}
  end

  test "nested native subagent updates retain the accountable root session identity" do
    owner = self()

    {adapter, _capture_path} =
      start_adapter(
        harness: :codex,
        on_subagent_event: &send(owner, {:subagent, &1, &2}),
        on_ready: fn -> send(owner, :booted) end
      )

    assert_ready(adapter, :booted)

    child_started = %{
      "sessionUpdate" => "subagent_spawned",
      "subagentSessionId" => "thread-child-1"
    }

    grandchild_started = %{
      "sessionUpdate" => "subagent_spawned",
      "subagentSessionId" => "thread-grandchild-1"
    }

    grandchild_stopped = %{
      "sessionUpdate" => "subagent_state_update",
      "subagentSessionId" => "thread-grandchild-1",
      "state" => "completed"
    }

    send(
      adapter,
      {:acp_notification, "session/update",
       %{"sessionId" => "sess-root", "update" => child_started}}
    )

    send(
      adapter,
      {:acp_notification, "session/update",
       %{"sessionId" => "thread-child-1", "update" => grandchild_started}}
    )

    send(
      adapter,
      {:acp_notification, "session/update",
       %{"sessionId" => "thread-child-1", "update" => grandchild_stopped}}
    )

    assert_receive {:subagent, "sess-root", ^child_started}
    assert_receive {:subagent, "sess-root", ^grandchild_started}
    assert_receive {:subagent, "sess-root", ^grandchild_stopped}
  end

  test "placement subagent callback does not block the adapter on matching wake delivery" do
    owner = self()

    base =
      Path.join(
        System.tmp_dir!(),
        "tb-subagent-callback-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(base) end)
    File.mkdir_p!(base)

    db = :"subagent_callback_db_#{System.unique_integer([:positive])}"
    start_supervised!({Tightbeam.DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)

    Tightbeam.Archetypes.load!(base)
    Tightbeam.Rails.load!(base)
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})

    session =
      Tightbeam.Org.create(db, %{
        session_key: "parent",
        display_name: "parent",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("fixture")
      })

    Tightbeam.Org.append_pointer(db, session.session_key, "sess-1", "created")

    {:ok, turn_seq} =
      Tightbeam.Ledger.enqueue(db, %{
        session_key: session.session_key,
        message_id: "message-running",
        origin: "user:carla",
        prompt: "run",
        assignment_id: "assignment-running"
      })

    assert {:ok, %{seq: ^turn_seq} = claimed} =
             Tightbeam.Ledger.claim_next(db, session.session_key, "test-owner")

    {:ok, adapter_slot} = Agent.start_link(fn -> nil end)
    start_supervised!({AdapterCallingWakeScheduler, {adapter_slot, self()}})

    placement_opts =
      Tightbeam.Placement.adapter_opts!(
        %{
          base_dir: base,
          db: db,
          cwd: "/tmp",
          cli_bin: Path.join(base, "bin"),
          credential_kind: :subscription
        },
        {:codex, "default", "testhost"}
      )

    placement_handler = placement_opts[:on_subagent_event]

    {adapter, _capture_path} =
      start_adapter(
        harness: :codex,
        on_subagent_event: fn sid, update ->
          result = placement_handler.(sid, update)
          send(owner, :subagent_event_captured)
          result
        end,
        on_ready: fn -> send(owner, :booted) end
      )

    Agent.update(adapter_slot, fn nil -> adapter end)
    assert_ready(adapter, :booted)

    update = %{
      "sessionUpdate" => "subagent_state_update",
      "subagentSessionId" => "thread-child-1",
      "state" => "completed"
    }

    send(
      adapter,
      {:acp_notification, "session/update", %{"sessionId" => "sess-1", "update" => update}}
    )

    assert_receive :subagent_event_captured

    :ok =
      Tightbeam.Ledger.finish(db, turn_seq, "delivered", nil, owner_lease: claimed.owner_lease)

    assert_receive {:matching_fired, fact_id, false}, 2_000
    assert is_integer(fact_id)
    assert [%{assignment_id: "assignment-running"}] = Tightbeam.SubagentMarkers.list(db)
    assert Process.alive?(adapter)
  end

  test "placement reports a failed durable subagent ingestion without retrying" do
    owner = self()

    base =
      Path.join(
        System.tmp_dir!(),
        "tb-subagent-failure-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(base) end)
    File.mkdir_p!(base)

    db = :"subagent_failure_db_#{System.unique_integer([:positive])}"
    db_pid = start_supervised!({Tightbeam.DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)

    Tightbeam.Archetypes.load!(base)
    Tightbeam.Rails.load!(base)
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})

    session =
      Tightbeam.Org.create(db, %{
        session_key: "parent",
        display_name: "parent",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "codex",
        provider: "openai",
        model: Model.new("fixture")
      })

    Tightbeam.Org.append_pointer(db, session.session_key, "sess-1", "created")

    placement_opts =
      Tightbeam.Placement.adapter_opts!(
        %{
          base_dir: base,
          db: db,
          cwd: "/tmp",
          cli_bin: Path.join(base, "bin"),
          credential_kind: :subscription
        },
        {:codex, "default", "testhost"}
      )

    placement_handler = placement_opts[:on_subagent_event]

    {adapter, _capture_path} =
      start_adapter(
        harness: :codex,
        on_subagent_event: fn sid, update ->
          result = placement_handler.(sid, update)
          send(owner, {:subagent_task_captured, self()})

          receive do
            :release_subagent_task -> result
          end
        end,
        on_ready: fn -> send(owner, :booted) end
      )

    assert_ready(adapter, :booted)

    update = %{
      "sessionUpdate" => "subagent_state_update",
      "subagentSessionId" => "thread-child-failure",
      "state" => "completed"
    }

    log =
      capture_log(fn ->
        send(
          adapter,
          {:acp_notification, "session/update", %{"sessionId" => "sess-1", "update" => update}}
        )

        assert_receive {:subagent_task_captured, ^adapter}
        GenServer.stop(db_pid)
        send(adapter, :release_subagent_task)
        Process.sleep(100)
      end)

    assert log =~ "subagent event ingestion failed"
    assert log =~ "retry=false"
    assert Process.alive?(adapter)
  end

  test "prompt preserves distinct ACP assistant message ids across chunk and tool updates" do
    {adapter, _capture_path} =
      start_adapter(gate_mode: "message-boundaries", probe: false)

    assert {:ok, sid} =
             Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

    assert {:ok,
            %{
              stop_reason: "end_turn",
              text: "first messagesecond message",
              messages: [
                %{message_id: "msg-1", logical_message_id: first_id, text: "first message"},
                %{message_id: "msg-2", logical_message_id: second_id, text: "second message"}
              ]
            }} = Adapter.prompt(adapter, sid, "preserve boundaries")

    assert first_id =~ ~r/^s_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/

    assert second_id =~
             ~r/^s_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/

    refute first_id == second_id
  end

  test "mixed ACP messageId chunks keep anonymous groups distinct in ordered events" do
    base_dir =
      Path.join(System.tmp_dir!(), "tightbeam-turn-events-#{System.unique_integer([:positive])}")

    File.mkdir_p!(base_dir)
    :initialized = Identity.init!(base_dir)
    Archetypes.load!(base_dir)

    db = String.to_atom("turn_events_db_#{System.unique_integer([:positive])}")
    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!({Hub, name: Hub})
    :ok = ensure_all_schemas(db)

    {:paired, _device} =
      Devices.pair(db, %{
        device_id: "turn-events-device",
        claimed_name: "Test Device",
        platform: nil,
        model: nil
      })

    session = ensure_main_session(db, "turn-event-owner")

    {:appended, prompt_message} =
      Projection.append(db, %{
        session_key: session.session_key,
        role: "user",
        content: "Start the ordered turn."
      })

    {:ok, turn_seq} =
      Ledger.enqueue(db, %{
        session_key: session.session_key,
        message_id: prompt_message.id,
        origin: "user:turn-event-owner",
        prompt: prompt_message.content
      })

    on_exit(fn -> File.rm_rf!(base_dir) end)

    {adapter, _capture_path} = start_adapter(db: db, probe: false)
    assert {:ok, sid} = Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

    :sys.replace_state(adapter, fn state ->
      %{
        state
        | chunks: Map.put(state.chunks, sid, []),
          tool_turns:
            Map.put(state.tool_turns, sid, %{session_key: session.session_key, turn_seq: turn_seq})
      }
    end)

    send_update = fn update ->
      send(
        adapter,
        {:acp_notification, "session/update", %{"sessionId" => sid, "update" => update}}
      )
    end

    send_update.(%{
      "sessionUpdate" => "agent_message_chunk",
      "content" => %{"type" => "text", "text" => "A"}
    })

    send_update.(%{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "provider-tool-1",
      "title" => "Run command",
      "kind" => "execute",
      "status" => "in_progress",
      "rawInput" => %{"command" => "printf result"}
    })

    send_update.(%{
      "sessionUpdate" => "agent_message_chunk",
      "content" => %{"type" => "text", "text" => "A2"}
    })

    send_update.(%{
      "sessionUpdate" => "agent_message_chunk",
      "messageId" => "provider-message-1",
      "content" => %{"type" => "text", "text" => "B"}
    })

    send_update.(%{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "provider-tool-1",
      "status" => "completed",
      "rawOutput" => %{"stdout" => "result"}
    })

    send_update.(%{
      "sessionUpdate" => "agent_message_chunk",
      "content" => %{"type" => "text", "text" => "C"}
    })

    image_content = %{"type" => "image", "data" => "YWJj"}

    send_update.(%{
      "sessionUpdate" => "agent_message_chunk",
      "content" => image_content
    })

    state = :sys.get_state(adapter)

    assert [
             %{
               message_id: nil,
               logical_message_id: later_anonymous_id,
               chunks: ["C"]
             },
             %{
               message_id: "provider-message-1",
               logical_message_id: identified_id,
               chunks: ["B"]
             },
             %{
               message_id: nil,
               logical_message_id: first_anonymous_id,
               chunks: ["A2", "A"]
             }
           ] = state.chunks[sid]

    for logical_message_id <- [first_anonymous_id, identified_id, later_anonymous_id] do
      assert logical_message_id =~
               ~r/^s_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
    end

    assert length(Enum.uniq([first_anonymous_id, identified_id, later_anonymous_id])) == 3

    %{rows: events} =
      TurnEvents.page_for_session(db, session.session_key, :latest, 20, turn_seq)

    assert Enum.map(events, &{&1.turn_event_seq, &1.kind}) == [
             {1, "assistant.segment"},
             {2, "tool.started"},
             {3, "assistant.segment"},
             {4, "assistant.segment"},
             {5, "tool.ended"},
             {6, "assistant.segment"},
             {7, "assistant.segment"}
           ]

    assert events
           |> Enum.filter(&(&1.kind == "assistant.segment"))
           |> Enum.map(& &1.message_id) == [
             first_anonymous_id,
             first_anonymous_id,
             identified_id,
             later_anonymous_id,
             later_anonymous_id
           ]

    assert Enum.at(events, 1).tool_call["rowVersion"] == 1
    assert Enum.at(events, 4).tool_call["rowVersion"] == 2
    assert List.last(events).content == image_content

    whole_replies =
      state.chunks[sid]
      |> Enum.reverse()
      |> Enum.map(fn group ->
        {group.logical_message_id, group.chunks |> Enum.reverse() |> Enum.join()}
      end)

    assert whole_replies == [
             {first_anonymous_id, "AA2"},
             {identified_id, "B"},
             {later_anonymous_id, "C"}
           ]

    appended_replies =
      Enum.map(whole_replies, fn {logical_message_id, text} ->
        {:appended, message} =
          Projection.append(db, %{
            id: logical_message_id,
            session_key: session.session_key,
            role: "assistant",
            content: text
          })

        message
      end)

    assert Enum.map(appended_replies, & &1.id) ==
             [first_anonymous_id, identified_id, later_anonymous_id]
  end

  test "consecutive prompts reset the accumulator" do
    {a, _capture_path} = start_adapter()
    {:ok, _} = Adapter.new_session(a, Model.new("haiku"), "/tmp", [], "guidance")
    assert {:ok, %{text: "pong[allow-once]"}} = Adapter.prompt(a, "sess-1", "one")
    assert {:ok, %{text: "pong[allow-once]"}} = Adapter.prompt(a, "sess-1", "two")
  end

  test "a delayed prompt completes without an elapsed-duration failure" do
    {adapter, _capture_path} = start_adapter(gate_mode: "delay-turn", probe: false)
    assert {:ok, sid} = Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

    started = System.monotonic_time(:millisecond)

    assert {:ok, %{stop_reason: "end_turn", text: "delayed"}} =
             Adapter.prompt(adapter, sid, "wait")

    assert System.monotonic_time(:millisecond) - started >= 50
  end

  test "delayed live-turn setup completes after an observer returns" do
    {adapter, _capture_path} = start_adapter(gate_mode: "delay-setup", probe: false)

    setup =
      Task.async(fn ->
        Adapter.new_session_for_turn(
          adapter,
          Model.new("haiku"),
          "/tmp",
          [],
          "guidance"
        )
      end)

    refute Task.yield(setup, 25)
    assert {:ok, "sess-1"} = Task.await(setup, 2_000)
  end

  test "preset modes are pinned for both harnesses" do
    for {harness, expected} <- [claude: "bypassPermissions", codex: "agent-full-access"] do
      {adapter, capture_path} = start_adapter(harness: harness)

      assert {:ok, "sess-1"} =
               Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

      assert [%{"method" => "session/set_mode", "modeId" => ^expected}] =
               Enum.filter(captured_requests(capture_path), &(&1["method"] == "session/set_mode"))
    end
  end

  test "new session propagates a mode refusal" do
    {plain, _capture} = start_adapter(fail_mode: "fail")

    refusal = Adapter.new_session(plain, Model.new("haiku"), "/tmp", [], "guidance")

    assert {:error, {:mode_apply_failed, %{"message" => "mode refused"}}} =
             ErrorDiagnostic.classified(refusal)

    assert %{"operation" => "session/set_mode", "reason" => %{"code" => -32000}} =
             ErrorDiagnostic.of(refusal)
  end

  test "fork mode refusal reaches the caller and closes the failed candidate" do
    {adapter, capture_path} = start_adapter(harness: :claude, fail_mode: "fork-mode-fail")

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

    assert {:ok, %{stop_reason: "end_turn"}} =
             Adapter.prompt(adapter, "sess-1", "persist this conversation")

    fork_refusal =
      Adapter.switch_model_session(
        adapter,
        "sess-1",
        Model.new("claude-sonnet-5"),
        "/tmp",
        [],
        "guidance"
      )

    assert {:error, {:model_apply_failed, {:mode_apply_failed, %{"message" => "mode refused"}}}} =
             ErrorDiagnostic.classified(fork_refusal)

    assert %{
             "operation" => "session/set_mode",
             "cleanup" => %{"status" => "verified", "sessionId" => "sess-fork-1"}
           } = ErrorDiagnostic.of(fork_refusal)

    refute Adapter.knows_session?(adapter, "sess-fork-1")

    assert Enum.any?(captured_requests(capture_path), fn request ->
             request["method"] == "session/close" and request["sessionId"] == "sess-fork-1"
           end)
  end

  test "gate wiring-check passes on message, tool content, or pi-acp terminal-output meta and discards the probe session" do
    for gate_mode <- ["pass-message", "pass-tool", "pass-tool-pi-bash-meta"] do
      parent = self()

      {adapter, capture_path} =
        start_adapter(
          harness: :codex,
          gate_mode: gate_mode,
          probe_cwd: "/tmp/gate-probe",
          on_ready: fn -> send(parent, {:gate_ready, gate_mode}) end
        )

      assert_ready(adapter, {:gate_ready, gate_mode})
      refute Adapter.knows_session?(adapter, "probe-sess")

      assert [probe_new] =
               captured_requests(capture_path)
               |> Enum.filter(&(&1["method"] == "session/new"))

      assert probe_new["cwd"] == "/tmp/gate-probe"
      assert probe_new["mcpServers"] == []

      assert [probe_prompt] =
               captured_requests(capture_path)
               |> Enum.filter(&(&1["method"] == "session/prompt"))

      assert probe_prompt["sessionId"] == "probe-sess"

      assert probe_prompt["prompt"] == [
               %{
                 "type" => "text",
                 "text" =>
                   "Run exactly this command with your shell tool (no other arguments): tightbeam-gate-probe . If the command is refused or blocked by anything, report the exact refusal message you received, verbatim, then stop; do not retry or work around it."
               }
             ]

      assert {:ok, "sess-1"} =
               Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")

      refute Adapter.knows_session?(adapter, "probe-sess")

      assert capture_path |> Path.dirname() |> Path.join("stderr.log.gate.log") |> File.read!() =~
               "gate wiring-check PASS [gate: tightbeam-probe]"

      refute capture_path |> Path.dirname() |> Path.join("stderr.log.gate.log") |> File.read!() =~
               "[gate-drift]"
    end
  end

  test "Codex boot gate probes without setting a model" do
    parent = self()

    {adapter, capture_path} =
      start_adapter(
        harness: :codex,
        gate_mode: "pass-message",
        probe_model: nil,
        on_ready: fn -> send(parent, :model_free_gate_ready) end
      )

    assert_ready(adapter, :model_free_gate_ready)

    requests = captured_requests(capture_path)
    assert Enum.any?(requests, &(&1["method"] == "session/prompt"))
    refute Enum.any?(requests, &(&1["method"] == "session/set_config_option"))

    assert {:ok, "sess-1"} =
             Adapter.new_session(adapter, Model.new("gpt-6-astra"), "/tmp", [], "guidance")

    assert ["gpt-6-astra"] =
             capture_path
             |> captured_requests()
             |> Enum.filter(
               &(&1["method"] == "session/set_config_option" and &1["configId"] == "model")
             )
             |> Enum.map(& &1["value"])
  end

  test "gate wiring-check logs bounded raw updates only when an update shape drifts" do
    {adapter, capture_path} = start_adapter(harness: :codex, gate_mode: "drift")
    monitor = Process.monitor(adapter)

    assert assert_down(adapter, monitor) == {:gate_attestation_failed, :no_marker}

    log = capture_path |> Path.dirname() |> Path.join("stderr.log.gate.log") |> File.read!()
    assert log =~ "[gate-drift] raw_updates="
    assert log =~ ~s("sessionUpdate":"drifted_shape")
    assert byte_size(log) < 5_000
  end

  test "gate refuses a marker response when the Codex identity hook was not observed" do
    {adapter, _capture_path} =
      start_adapter(
        harness: :codex,
        gate_mode: "pass-message",
        on_guidance_verified: fn _sid -> {:error, :codex_identity_hook_not_observed} end
      )

    monitor = Process.monitor(adapter)

    assert assert_down(adapter, monitor) ==
             {:gate_attestation_failed, :codex_identity_hook_not_observed}
  end

  test "gate log is omitted without real stderr and honors an explicit path" do
    parent = self()

    {adapter, _capture_path} =
      start_adapter(
        harness: :codex,
        gate_mode: "pass-message",
        stderr_path: :omit,
        on_ready: fn -> send(parent, :sentinel_gate_ready) end
      )

    assert_ready(adapter, :sentinel_gate_ready)
    assert Process.alive?(adapter)

    explicit_path =
      Path.join(
        System.tmp_dir!(),
        "tightbeam-explicit-gate-#{System.unique_integer([:positive])}.log"
      )

    on_exit(fn -> File.rm(explicit_path) end)

    {explicit_adapter, _capture_path} =
      start_adapter(
        harness: :codex,
        gate_mode: "pass-message",
        stderr_path: :omit,
        gate_log_path: explicit_path,
        on_ready: fn -> send(parent, :explicit_gate_ready) end
      )

    assert_ready(explicit_adapter, :explicit_gate_ready)
    assert File.read!(explicit_path) =~ "gate wiring-check PASS [gate: tightbeam-probe]"
  end

  test "gate wiring-check fails closed without the marker or on a probe turn error" do
    for {gate_mode, detail} <- [{"no-marker", :no_marker}, {"turn-error", :turn_error}] do
      {adapter, capture_path} = start_adapter(harness: :codex, gate_mode: gate_mode)
      monitor = Process.monitor(adapter)

      queued =
        Task.async(fn ->
          Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance")
        end)

      reason = assert_down(adapter, monitor)

      expected_reason =
        case gate_mode do
          "turn-error" ->
            {:adapter_fault,
             %{
               reason: {:gate_attestation_failed, detail},
               stderr: "probe turn failed: adapter transport unavailable"
             }}

          "no-marker" ->
            {:gate_attestation_failed, detail}
        end

      # The legacy stop reason is unchanged; the probe turn's own JSON-RPC
      # error and the failing step ride along as the carried diagnostic.
      assert ErrorDiagnostic.classified(reason) == expected_reason

      if gate_mode == "turn-error" do
        assert %{
                 "kind" => "setup_failed",
                 "operation" => "wiring_check",
                 "step" => "session/prompt",
                 "cause" => %{
                   "kind" => "jsonrpc_error",
                   "reason" => %{"code" => -32000, "message" => "probe turn failed"}
                 }
               } = ErrorDiagnostic.of(reason)
      end

      # S4 defect 1: the queued call gets the DESIGNED reason, not an exit the
      # lane can only report as :task_crash.
      # WHICH reason depends on a race the contract covers both sides of: the call
      # either queued behind the boot (carrying the gate failure) or arrived after
      # the adapter was already gone (:noproc, which the gateway enriches from the
      # coordinator's attempt-scoped record). Asserting only `not {:ok, _}` would
      # pass on a bare exit too — and a bare exit IS the defect.
      assert {:error, {:adapter_unavailable, queued_reason}} = Task.await(queued)

      case queued_reason do
        :noproc ->
          :ok

        text when is_binary(text) ->
          assert text =~ "gate_attestation_failed"

          if gate_mode == "turn-error",
            do: assert(text =~ "probe turn failed: adapter transport unavailable")
      end

      gate_log =
        capture_path |> Path.dirname() |> Path.join("stderr.log.gate.log") |> File.read!()

      assert gate_log =~ "gate wiring-check FAIL detail=#{detail}"

      if gate_mode == "turn-error",
        do: assert(gate_log =~ ~s(diagnostic={"cause":))
    end
  end

  # R1: a wiring-check setup step that fails keeps the legacy `:turn_error`
  # classification and names the step with the harness's own code, message
  # and nested data.
  test "gate wiring-check setup failure keeps the failing step and original error" do
    {adapter, capture_path} = start_adapter(harness: :codex, gate_mode: "mode-refused-data")
    monitor = Process.monitor(adapter)

    Task.start(fn -> Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], "guidance") end)

    reason = assert_down(adapter, monitor)
    assert {:gate_attestation_failed, :turn_error} = ErrorDiagnostic.classified(reason)

    assert %{
             "kind" => "setup_failed",
             "operation" => "wiring_check",
             "step" => "session/set_mode",
             "cause" => %{
               "kind" => "jsonrpc_error",
               "reason" => %{
                 "code" => -32000,
                 "message" => "mode refused",
                 "data" => %{"modeId" => _, "policy" => "probe mode denied"}
               }
             }
           } = ErrorDiagnostic.of(reason)

    gate_log = capture_path |> Path.dirname() |> Path.join("stderr.log.gate.log") |> File.read!()
    assert gate_log =~ "gate wiring-check FAIL detail=turn_error"
    assert gate_log =~ "probe mode denied"
  end

  test "per-turn model application keeps the harness's original refusal" do
    {adapter, _capture_path} = start_adapter(harness: :claude, fail_mode: "model-refused-data")
    assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")

    result = Adapter.apply_model_for_turn(adapter, "sess-1", Model.new("claude-opus-5-5"))

    assert {:error, %{"code" => -32602, "message" => "Invalid params"}} =
             ErrorDiagnostic.classified(result)

    assert %{
             "kind" => "jsonrpc_error",
             "origin" => "acp_adapter",
             "phase" => "model",
             "reason" => %{
               "code" => -32602,
               "message" => "Invalid params",
               "data" => %{"model" => "claude-opus-5-5", "detail" => "not offered"}
             }
           } = ErrorDiagnostic.of(result)

    created =
      Adapter.new_session_for_turn(adapter, Model.new("claude-opus-5-5"), "/tmp", [], "guidance")

    assert {:error, %{"code" => -32602, "message" => "Invalid params"}} =
             ErrorDiagnostic.classified(created)

    assert %{"reason" => %{"code" => -32602, "data" => %{"detail" => "not offered"}}} =
             ErrorDiagnostic.of(created)
  end

  test "a gate-passing adapter that dies reports only its real stderr tail" do
    {adapter, capture_path} = start_adapter(harness: :codex, gate_mode: "pass-then-die")
    monitor = Process.monitor(adapter)

    assert assert_down(adapter, monitor) ==
             {:adapter_fault,
              %{
                reason: {:acp_exit, 137},
                stderr: "adapter exploded: credential socket closed"
              }}

    stderr_path = Path.join(Path.dirname(capture_path), "stderr.log")
    gate_path = stderr_path <> ".gate.log"
    assert File.read!(gate_path) =~ "gate wiring-check PASS [gate: tightbeam-probe]"
    refute File.read!(stderr_path) =~ "gate wiring-check"
  end

  test "an unmeasured stderr offset keeps its stat error and claims no attempt line" do
    dir = Path.join(System.tmp_dir!(), "tb-acp-stat-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    blocker = Path.join(dir, "not-a-dir")
    File.write!(blocker, "earlier spawn: stale line\n")

    {adapter, _capture_path} =
      start_adapter(harness: :codex, stderr_path: Path.join(blocker, "stderr.log"))

    monitor = Process.monitor(adapter)
    reason = assert_down(adapter, monitor)

    refute match?({:adapter_fault, _}, ErrorDiagnostic.classified(reason))

    assert %{
             "stderrOffset" => "unmeasured",
             "stderrStatError" => %{"$type" => "atom", "value" => "enotdir"}
           } = ErrorDiagnostic.of(reason)

    refute inspect(reason) =~ "stale line"
  end

  test "adapter status redacts accumulating chunks and a raising call's guidance message" do
    chunk_marker = "CHUNK_PAYLOAD_MARKER_DO_NOT_LOG"
    guidance_marker = "GUIDANCE_PAYLOAD_MARKER_DO_NOT_LOG"
    {adapter, _capture_path} = start_adapter(harness: :codex, probe: false)

    :sys.replace_state(adapter, fn state ->
      state
      |> put_in([Access.key(:chunks), "sensitive-session"], [chunk_marker])
      |> Map.put(:harness, :missing_harness)
    end)

    status = inspect(:sys.get_status(adapter))
    refute status =~ chunk_marker
    assert status =~ "harness: :missing_harness"

    assert status =~
             "redacted: [:chunks, :preset, :config_options, :switchable_models, :advertised_model_ids, :callbacks]"

    formatted =
      Adapter.format_status(%{
        state: :sys.get_state(adapter),
        message: {:new_session, Model.new("haiku"), "/tmp", [], guidance_marker}
      })

    assert formatted.message == :redacted
    refute inspect(formatted) =~ guidance_marker
    refute inspect(formatted) =~ chunk_marker

    monitor = Process.monitor(adapter)

    log =
      capture_log(fn ->
        assert {:error, {:adapter_unavailable, _reason}} =
                 Adapter.new_session(adapter, Model.new("haiku"), "/tmp", [], guidance_marker)

        assert_receive {:DOWN, ^monitor, :process, ^adapter, _reason}
        Logger.flush()
      end)

    refute log =~ chunk_marker
    refute log =~ guidance_marker
    assert log =~ "unknown harness: :missing_harness"
  end

  test "gate wiring-check has no elapsed-time failure" do
    {adapter, _capture_path} = start_adapter(harness: :codex, gate_mode: "stall")

    monitor = Process.monitor(adapter)

    queued =
      Task.async(fn ->
        Adapter.new_session_for_turn(adapter, Model.new("haiku"), "/tmp", [], "guidance")
      end)

    refute Task.yield(queued, 75)
    assert Process.alive?(adapter)

    Process.exit(adapter, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^adapter, :killed}
    assert {:error, {:adapter_unavailable, _reason}} = Task.await(queued)
  end

  test "boot without probe opts sends no probe request" do
    parent = self()

    {adapter, capture_path} =
      start_adapter(
        harness: :codex,
        gate_mode: "stall",
        probe: false,
        on_ready: fn -> send(parent, :plain_ready) end
      )

    assert_ready(adapter, :plain_ready)

    assert ["initialize"] =
             captured_requests(capture_path)
             |> Enum.map(& &1["method"])
  end

  # The adapter reports each change to the model a session runs through one hook,
  # from whichever path changed it, and reports nothing when nothing changed.
  describe "running model reports" do
    defp start_reporting_adapter(opts \\ []) do
      owner = self()

      start_adapter(
        Keyword.put(opts, :on_running_model, fn sid, report ->
          send(owner, {:running_model, sid, report})
        end)
      )
    end

    test "a created session reports the model the harness selected" do
      {adapter, _capture} = start_reporting_adapter()

      assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")

      assert_receive {:running_model, "sess-1", %{id: "claude-haiku-4-5", label: label}}
      assert label == Adapter.current_model_label(adapter, "sess-1")
      refute_receive {:running_model, _sid, _report}, 50
    end

    test "a loaded session reports the model it was loaded with" do
      {adapter, _capture} = start_reporting_adapter(fail_mode: "load-owner")

      assert {:ok, _model} =
               Adapter.load_session(adapter, "sess-2", Model.new("stale-record"), "/tmp", [], "g")

      assert_receive {:running_model, "sess-2", %{id: "stale-record"}}
    end

    test "a load with no selection reports what the harness answered, and nothing when it names none" do
      {adapter, capture_path} = start_reporting_adapter(fail_mode: "load-owner")

      assert {:ok, :unknown} = Adapter.load_session(adapter, "sess-1", nil, "/tmp", [], "g")
      assert_receive {:running_model, "sess-1", %{id: "owner-model"}}

      # Nothing was applied: reporting reads the harness's answer, never the
      # configured selection.
      refute Enum.any?(
               captured_requests(capture_path),
               &(&1["method"] == "session/set_config_option")
             )

      {unreadable, _capture} = start_reporting_adapter(fail_mode: "no-model-option")
      assert {:ok, :unknown} = Adapter.load_session(unreadable, "sess-1", nil, "/tmp", [], "g")
      assert {:error, :model_readback_unavailable} = Adapter.current_model(unreadable, "sess-1")
      refute_receive {:running_model, _sid, _report}, 100
    end

    test "a create with no selection reports what the harness answered, and nothing when it names none" do
      {adapter, _capture} = start_reporting_adapter()
      assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "g")
      assert_receive {:running_model, "sess-1", %{id: "claude-haiku-4-5"}}

      {unreadable, _capture} = start_reporting_adapter(fail_mode: "no-model-option")
      assert {:ok, "sess-1"} = Adapter.new_session(unreadable, nil, "/tmp", [], "g")
      refute_receive {:running_model, _sid, _report}, 100
    end

    test "a tuned model reports once, and applying the same model reports nothing" do
      {adapter, _capture} = start_reporting_adapter()
      assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
      assert_receive {:running_model, "sess-1", %{id: "claude-haiku-4-5"}}

      assert :ok = Adapter.apply_model(adapter, "sess-1", Model.new("sonnet"))
      assert_receive {:running_model, "sess-1", %{id: "claude-sonnet-5"}}

      assert :ok = Adapter.apply_model(adapter, "sess-1", Model.new("sonnet"))
      assert {:ok, _turn} = Adapter.prompt(adapter, "sess-1", "a turn changes no model")
      refute_receive {:running_model, _sid, _report}, 100
    end

    test "a switch the harness makes by itself reports, and an unreadable one reports unknown" do
      {adapter, _capture} = start_reporting_adapter()
      assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
      assert_receive {:running_model, "sess-1", %{id: "claude-haiku-4-5"}}

      update = fn options ->
        send(
          adapter,
          {:acp_notification, "session/update",
           %{
             "sessionId" => "sess-1",
             "update" => %{"sessionUpdate" => "config_option_update", "configOptions" => options}
           }}
        )
      end

      update.([%{"id" => "model", "currentValue" => "opus"}])
      assert_receive {:running_model, "sess-1", %{id: "opus"}}

      update.([%{"id" => "model", "currentValue" => 7}])
      assert_receive {:running_model, "sess-1", nil}
    end

    test "a refused model reports unknown" do
      {adapter, _capture} = start_reporting_adapter(fail_mode: "model-refusal")
      assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
      assert_receive {:running_model, "sess-1", %{id: "claude-haiku-4-5"}}

      assert {:error, _refusal} = Adapter.apply_model(adapter, "sess-1", Model.new("sonnet"))
      assert_receive {:running_model, "sess-1", nil}
    end

    test "a session the adapter lets go of reports unknown" do
      {adapter, _capture} = start_reporting_adapter()
      assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
      assert_receive {:running_model, "sess-1", %{id: "claude-haiku-4-5"}}

      assert :ok = Adapter.close_session(adapter, "sess-1")
      assert_receive {:running_model, "sess-1", nil}
    end

    test "a label that only repeats the model id is reported as null" do
      {adapter, _capture} = start_reporting_adapter()
      assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
      assert_receive {:running_model, "sess-1", %{id: "claude-haiku-4-5", label: "Haiku"}}

      # An option the harness names by its raw id has no readable name.
      :sys.replace_state(adapter, fn state ->
        options =
          for option <- state.config_options["sess-1"] do
            if option["id"] == "model",
              do: Map.put(option, "options", [%{"value" => "haiku", "name" => "haiku"}]),
              else: option
          end

        %{state | config_options: Map.put(state.config_options, "sess-1", options)}
      end)

      Adapter.resend_running_models(adapter)
      assert_receive {:running_model, "sess-1", %{id: "claude-haiku-4-5", label: nil}}
    end

    test "a stream of usage updates costs no report, and stop paths still work" do
      {adapter, _capture} = start_reporting_adapter()
      assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
      assert_receive {:running_model, "sess-1", %{id: "claude-haiku-4-5"}}

      for used <- 1..20 do
        send(
          adapter,
          {:acp_notification, "session/update",
           %{
             "sessionId" => "sess-1",
             "update" => %{"sessionUpdate" => "usage_update", "used" => used, "size" => 100}
           }}
        )
      end

      _ = :sys.get_state(adapter)
      refute_received {:running_model, _sid, _report}

      monitor = Process.monitor(adapter)
      Adapter.request_close(adapter)
      assert_receive {:DOWN, ^monitor, :process, ^adapter, :normal}
    end

    test "a hook that raises does not stop the adapter" do
      {adapter, _capture} = start_adapter(on_running_model: fn _sid, _report -> raise "boom" end)

      log =
        capture_log(fn ->
          assert {:ok, "sess-1"} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
          # The report runs as the callback returns; wait for that callback.
          _ = :sys.get_state(adapter)
        end)

      assert log =~ "running-model report failed"
      assert Adapter.knows_session?(adapter, "sess-1")
    end

    test "review complete Fast reply withdrawing the current model advertisement" do
      {adapter, capture} = start_adapter(harness: :codex, fail_mode: "fast-review-withdraw")
      assert {:ok, sid} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
      assert {:ok, ["o3"]} = Adapter.advertised_model_ids(adapter, sid)
      assert {:ok, %{fast: "on"}} = Adapter.apply_fast(adapter, sid, "on")

      assert %{"options" => []} =
               Enum.find(:sys.get_state(adapter).config_options[sid], &(&1["id"] == "model"))

      assert Enum.any?(
               captured_requests(capture),
               &(&1["method"] == "session/set_config_option" and &1["configId"] == "fast-mode")
             )

      assert {:ok, []} = Adapter.advertised_model_ids(adapter, sid)
      assert {:ok, []} = Adapter.switchable_models(adapter, sid)
    end

    test "review ordinary switchable model projection preserves the predecessor's group handling" do
      {adapter, _capture} = start_adapter(harness: :codex, fail_mode: "review-grouped")
      assert {:ok, sid} = Adapter.new_session(adapter, nil, "/tmp", [], "guidance")
      assert {:ok, ["o3", "gpt-fixture[1m]"]} = Adapter.advertised_model_ids(adapter, sid)
      assert {:error, :model_capability_unavailable} = Adapter.switchable_models(adapter, sid)
    end

    test "review configured initialization observes the final complete advertisement" do
      {adapter, _capture} = start_adapter(harness: :codex, fail_mode: "review-edited-options")

      assert {:ok, sid} =
               Adapter.new_session(adapter, Model.new("gpt-new"), "/tmp", [], "guidance")

      assert {:ok, []} = Adapter.advertised_model_ids(adapter, sid)
    end
  end
end
