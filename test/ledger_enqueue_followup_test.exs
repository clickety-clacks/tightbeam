defmodule Tightbeam.LedgerEnqueueFollowupTest do
  use Tightbeam.TestCase, async: false
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  alias Tightbeam.{DB, Gateway, Ledger, Model, NoticeBatcher, Org, Rules}
  alias Tightbeam.Recognition.RowCommitEffects

  # Refuses the first effect transaction, so the enqueue commits and its
  # follow-up is left owed, as when the caller stops right after the commit.
  defmodule EffectRefusal do
    use GenServer
    def start_link(db), do: GenServer.start_link(__MODULE__, db)
    def init(db), do: {:ok, %{db: db, refused: false}}

    def handle_call({:transaction_until, _, _}, _from, %{refused: false} = state),
      do: {:reply, {:error, %DB.Overloaded{}}, %{state | refused: true}}

    def handle_call(request, _from, state), do: {:reply, GenServer.call(state.db, request), state}
  end

  @rule_name "enqueue-followup-probe"
  @holder "enqueue-followup-holder"

  setup do
    db = :"enqueue_followup_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)

    base_dir =
      Path.join(
        System.tmp_dir!(),
        "tightbeam-enqueue-followup-#{System.unique_integer([:positive])}"
      )

    rules = Path.join(base_dir, "identity/rules")
    File.mkdir_p!(rules)

    on_exit(fn ->
      File.rm_rf!(base_dir)
      Rules.load!(System.tmp_dir!() <> "/missing-rules-reset", [])
    end)

    handlers = Gateway.handlers(%{db: db, wake_tick_ms: 1_000})
    :ok = Tightbeam.FilingRemedy.install_handlers(db, handlers)

    File.write!(Path.join(rules, "rule.toml"), """
    [[rule]]
    archetypes = ["*"]
    name = "#{@rule_name}"
    verb = "post"
    edges = ["row-commit"]
    effect = "notice"
    text = "observe a queued turn"
    deny_when = [{ fact = "turn.queued_count", op = "gte", value = 1 }]

    [rule.notice]
    target_session = "{session_key}"
    prompt = "queued by {caller_origin}"
    """)

    Rules.load!(base_dir, Map.keys(handlers))

    Org.create(db, %{
      session_key: @holder,
      display_name: "holder",
      kind: "custom",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    registry = :"enqueue_followup_registry_#{System.unique_integer([:positive])}"
    lane = :"enqueue_followup_lane_#{System.unique_integer([:positive])}"
    start_supervised!({Tightbeam.ConnRegistry, name: registry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, lane})

    %{
      db: db,
      registry: registry,
      lane: lane,
      retry: :sys.get_state(GenServer.whereis(db)).retry
    }
  end

  # Ledger.enqueue/2 has no production caller; converting it proves the data
  # format end to end through a real commit and the row-commit reactions.
  test "an enqueue stopped after commit finishes exactly once under a later handler build", ctx do
    proxy = start_supervised!({EffectRefusal, ctx.db})

    {{:ok, seq}, _log} =
      with_log(fn ->
        Ledger.enqueue(proxy, %{
          session_key: @holder,
          message_id: "enqueue-followup-1",
          origin: "agent:enqueue-caller",
          prompt: "queued while the follow-up is owed"
        })
      end)

    assert {:ok, [["queued"]]} = DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])
    assert notice_count(ctx.db) == 0

    # The owed work is data: a kind and facts, no module, checksum or function.
    assert {:ok, [[2, payload, 0, 0]]} =
             DB.query(ctx.db, "SELECT version,payload,attempts,flagged FROM pending_recognition")

    assert %{"kind" => "row-commit-effects", "kindVersion" => 1, "source" => source} =
             JSON.decode!(payload)

    assert source == "queued_turn:#{seq}"
    refute payload =~ "Elixir."

    # A format-1 closure row written beside it, from a module that is rebuilt
    # below, shows the hazard the data row avoids.
    closure_proxy =
      start_supervised!(Supervisor.child_spec({EffectRefusal, ctx.db}, id: :closure))

    compile_probe!("")

    capture_log(fn ->
      assert {:ok, :closure} =
               DB.transaction_then(
                 closure_proxy,
                 fn _ -> :closure end,
                 apply(probe(), :callback, [])
               )
    end)

    # Later build: recompile the installed handler and the closure's module.
    before = RowCommitEffects.module_info(:md5)
    later_build!()
    compile_probe!("def later_build?, do: true")
    assert RowCommitEffects.module_info(:md5) != before

    capture_log(fn ->
      retry_now(ctx.db, ctx.retry)
      retry_now(ctx.db, ctx.retry)
    end)

    # The replay produced exactly one notice, addressed to the holder, with
    # its prompt expanded from the committed turn.
    assert {:ok, [[notice_id, @holder, "queued by agent:enqueue-caller", "pending"]]} =
             DB.query(
               ctx.db,
               "SELECT wakeId,sessionKey,prompt,state FROM wakes WHERE origin=?1",
               ["remedy:" <> @rule_name]
             )

    assert {:ok, [[1, 2]]} =
             DB.query(ctx.db, "SELECT version,attempts FROM pending_recognition")

    # Normal due delivery: once the holder's turn has run, the notice batcher
    # delivers the notice as one batch carrier turn.
    {:ok, claimed} = Ledger.claim_next(ctx.db, @holder, "enqueue-followup")

    :ok =
      Ledger.finish(ctx.db, claimed.seq, "delivered", nil, owner_lease: claimed.owner_lease)

    assert [carrier_id] = deliver_due(ctx)
    assert {:ok, [[@holder, "queued", prompt]]} = carrier_turn(ctx.db, carrier_id)
    assert prompt =~ "source=#{notice_id}"
    assert prompt =~ "queued by agent:enqueue-caller"
    assert linked_turns(ctx.db, notice_id) == [carrier_id]

    # The database holds exactly the enqueued turn and the carrier. Checking
    # every turn, not only the notice's receipt, catches an extra delivery.
    {:ok, [[carrier_seq]]} =
      DB.query(ctx.db, "SELECT seq FROM turns WHERE wakeId=?1", [carrier_id])

    assert all_turn_seqs(ctx.db) == [seq, carrier_seq]

    # Run the carrier so the holder is idle, then retry and deliver again.
    assert {:ok, %{seq: ^carrier_seq} = carrier} =
             Ledger.claim_next(ctx.db, @holder, "enqueue-followup")

    :ok =
      Ledger.finish(ctx.db, carrier_seq, "delivered", nil, owner_lease: carrier.owner_lease)

    capture_log(fn -> retry_now(ctx.db, ctx.retry) end)
    assert deliver_due(ctx) == []
    assert notice_count(ctx.db) == 1
    assert linked_turns(ctx.db, notice_id) == [carrier_id]
    assert all_turn_seqs(ctx.db) == [seq, carrier_seq]
  end

  defp all_turn_seqs(db) do
    {:ok, rows} = DB.query(db, "SELECT seq FROM turns ORDER BY seq")
    List.flatten(rows)
  end

  defp deliver_due(ctx) do
    NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1_000,
      conn_registry: ctx.registry,
      lane_manager: ctx.lane
    )
  end

  defp carrier_turn(db, carrier_id),
    do: DB.query(db, "SELECT sessionKey,status,prompt FROM turns WHERE wakeId=?1", [carrier_id])

  # Turns delivering the notice, named by the wake each turn carried.
  defp linked_turns(db, notice_id) do
    {:ok, rows} =
      DB.transaction(db, &NoticeBatcher.source_delivery_turns_in_txn(&1, notice_id))

    for [seq, _status, _assignment] <- rows do
      {:ok, [[wake_id]]} = DB.query(db, "SELECT wakeId FROM turns WHERE seq=?1", [seq])
      wake_id
    end
  end

  defp notice_count(db) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT COUNT(*) FROM wakes WHERE origin=?1", ["remedy:" <> @rule_name])

    count
  end

  defp probe, do: Tightbeam.LedgerEnqueueFollowupTest.ClosureProbe

  defp compile_probe!(extra) do
    capture_io(:stderr, fn ->
      Code.compile_string("""
      defmodule #{inspect(probe())} do
        def callback, do: fn _txn, result -> result end
        #{extra}
      end
      """)
    end)
  end

  defp later_build! do
    module = RowCommitEffects
    {^module, beam, file} = :code.get_object_code(module)

    on_exit(fn ->
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, file, beam)
    end)

    source =
      File.read!(Path.expand("../lib/tightbeam/recognition/row_commit_effects.ex", __DIR__))

    later = String.replace(source, ~r/\nend\s*\z/, "\n\n  def later_build?, do: true\nend\n")
    assert later != source
    capture_io(:stderr, fn -> Code.compile_string(later, "row_commit_effects_later.ex") end)
  end

  defp retry_now(db, retry) do
    :ok = DB.execute(db, "UPDATE pending_recognition SET nextAt=0 WHERE flagged=0")
    send(retry, :retry)
    :sys.get_state(retry)
  end
end
