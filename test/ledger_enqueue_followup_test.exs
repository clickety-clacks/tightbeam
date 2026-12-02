defmodule Tightbeam.LedgerEnqueueFollowupTest do
  use Tightbeam.TestCase, async: false
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  alias Tightbeam.{DB, Gateway, Ledger, Model, Org, Rules}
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
      session_key: "enqueue-followup-holder",
      display_name: "holder",
      kind: "custom",
      owner_user_id: "flynn",
      origin: "user:flynn",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    %{db: db, retry: :sys.get_state(GenServer.whereis(db)).retry}
  end

  # Ledger.enqueue/2 has no production caller; converting it proves the data
  # format end to end through a real commit and the row-commit reactions.
  test "an enqueue stopped after commit finishes exactly once under a later handler build", ctx do
    proxy = start_supervised!({EffectRefusal, ctx.db})

    {{:ok, seq}, _log} =
      with_log(fn ->
        Ledger.enqueue(proxy, %{
          session_key: "enqueue-followup-holder",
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

    assert notice_count(ctx.db) == 1

    assert {:ok, [[1, 2]]} =
             DB.query(ctx.db, "SELECT version,attempts FROM pending_recognition")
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
