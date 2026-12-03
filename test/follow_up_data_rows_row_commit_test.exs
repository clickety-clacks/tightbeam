defmodule Tightbeam.FollowUpDataRowsRowCommitTest do
  # The plain row-commit sites store their follow-up as data when follow-up
  # data rows are enabled. A turn claim is one of them: it commits, its
  # follow-up is left owed, and a later build replays it.
  use Tightbeam.TestCase, async: false
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  alias Tightbeam.{DB, Gateway, Ledger, Model, Org, Rules}
  alias Tightbeam.Recognition.RowCommitEffects

  # Refuses the first effect transaction, so the claim commits and its
  # follow-up is left owed, as when the caller stops right after the commit.
  defmodule EffectRefusal do
    use GenServer
    def start_link(db), do: GenServer.start_link(__MODULE__, db)
    def init(db), do: {:ok, %{db: db, refused: false}}

    def handle_call({:transaction_until, _, _}, _from, %{refused: false} = state),
      do: {:reply, {:error, %DB.Overloaded{}}, %{state | refused: true}}

    def handle_call(request, _from, state), do: {:reply, GenServer.call(state.db, request), state}
  end

  @rule_name "claim-followup-probe"
  @data_holder "claim-followup-data"
  @closure_holder "claim-followup-closure"

  setup do
    previous = Application.fetch_env(:tightbeam, :follow_up_data_rows)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :follow_up_data_rows, value)
        :error -> Application.delete_env(:tightbeam, :follow_up_data_rows)
      end
    end)

    db = :"claim_followup_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Tightbeam.Schema.ensure_all(db)

    base_dir =
      Path.join(System.tmp_dir!(), "tightbeam-claim-followup-#{System.unique_integer([:positive])}")

    rules = Path.join(base_dir, "identity/rules")
    File.mkdir_p!(rules)

    on_exit(fn ->
      File.rm_rf!(base_dir)
      Rules.load!(System.tmp_dir!() <> "/missing-rules-reset", [])
    end)

    handlers = Gateway.handlers(%{db: db, wake_tick_ms: 1_000})
    :ok = Tightbeam.FilingRemedy.install_handlers(db, handlers)

    # No rules yet, so the turns queued below file nothing.
    Rules.load!(base_dir, Map.keys(handlers))

    for holder <- [@data_holder, @closure_holder] do
      Org.create(db, %{
        session_key: holder,
        display_name: holder,
        kind: "custom",
        owner_user_id: "flynn",
        origin: "user:flynn",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

      {:ok, _seq} =
        Ledger.enqueue(db, %{
          session_key: holder,
          message_id: "claim-followup-#{holder}",
          origin: "agent:claim-caller",
          prompt: "a turn to claim"
        })
    end

    # A notice when a post turn starts running; only the claims below file
    # one. The condition names a running-turn fact, which is what makes the
    # rule consider that row change, and holds for these turns: their caller
    # is no session.
    File.write!(Path.join(rules, "rule.toml"), """
    [[rule]]
    archetypes = ["*"]
    name = "#{@rule_name}"
    verb = "post"
    edges = ["row-commit"]
    effect = "notice"
    text = "observe a claimed turn"
    deny_when = [{ fact = "session.working_without_open_assignment", op = "eq", value = false }]

    [rule.notice]
    target_session = "{session_key}"
    prompt = "claimed for {caller_origin}"
    """)

    Rules.load!(base_dir, Map.keys(handlers))
    assert notice_count(db) == 0
    %{db: db, notices: 0, retry: :sys.get_state(GenServer.whereis(db)).retry}
  end

  test "a claim stopped after commit finishes exactly once under a later build", ctx do
    Application.put_env(:tightbeam, :follow_up_data_rows, true)
    proxy = start_supervised!({EffectRefusal, ctx.db})

    {{:ok, %{seq: data_seq}}, _log} =
      with_log(fn -> Ledger.claim_next(proxy, @data_holder, "claim-followup") end)

    assert notice_count(ctx.db) == ctx.notices

    # The owed work is data: a kind and facts, no module, checksum or function.
    assert [[2, payload, 0, 0]] = pending(ctx.db)

    assert %{"kind" => "row-commit-effects", "kindVersion" => 1, "source" => source} =
             JSON.decode!(payload)

    assert source == "running_turn:#{data_seq}"
    refute payload =~ "Elixir."

    # With the setting off, the same site stores today's closure row.
    Application.put_env(:tightbeam, :follow_up_data_rows, false)

    closure_proxy =
      start_supervised!(Supervisor.child_spec({EffectRefusal, ctx.db}, id: :closure_claim))

    {{:ok, %{seq: closure_seq}}, _log} =
      with_log(fn -> Ledger.claim_next(closure_proxy, @closure_holder, "claim-followup") end)

    {:ok, [[closure_payload]]} =
      DB.query(ctx.db, "SELECT payload FROM pending_recognition WHERE version=1")

    ledger_md5 = Ledger.module_info(:md5)

    assert {Ledger, ^ledger_md5, callback, _result, transitions, false} =
             :erlang.binary_to_term(closure_payload)

    assert is_function(callback, 2)
    assert :erlang.fun_info(callback, :module) == {:module, Ledger}
    assert %{verb: "post", row_id: ^closure_seq} = Enum.find(transitions, &(&1.domain == "running_turn"))

    # Later build: the module that defined the claim's follow-up and the
    # installed handler are both rebuilt.
    handler_md5 = RowCommitEffects.module_info(:md5)
    later_build!(Ledger, "../lib/tightbeam/ledger.ex")
    later_build!(RowCommitEffects, "../lib/tightbeam/recognition/row_commit_effects.ex")
    assert Ledger.module_info(:md5) != ledger_md5
    assert RowCommitEffects.module_info(:md5) != handler_md5

    capture_log(fn ->
      retry_now(ctx.db, ctx.retry)
      retry_now(ctx.db, ctx.retry)
    end)

    # The data row replayed: exactly one more notice, for the claimed turn's
    # holder.
    assert notice_count(ctx.db) == ctx.notices + 1

    assert {:ok, [[@data_holder, "claimed for process:tightbeam"]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,prompt FROM wakes WHERE origin=?1 ORDER BY rowid DESC LIMIT 1",
               ["remedy:" <> @rule_name]
             )

    # The closure row is refused by the later build and is still owed.
    assert [[1, ^closure_payload, attempts, 0]] = pending(ctx.db)
    assert attempts >= 1

    # Retrying again adds nothing for the settled data row.
    capture_log(fn -> retry_now(ctx.db, ctx.retry) end)
    assert notice_count(ctx.db) == ctx.notices + 1
  end

  defp pending(db) do
    {:ok, rows} =
      DB.query(db, "SELECT version,payload,attempts,flagged FROM pending_recognition ORDER BY version DESC")

    rows
  end

  defp notice_count(db) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT COUNT(*) FROM wakes WHERE origin=?1", ["remedy:" <> @rule_name])

    count
  end

  # Recompile a module from its source with one extra function, as a later
  # build would, and restore the loaded build afterwards.
  defp later_build!(module, relative) do
    {^module, beam, file} = :code.get_object_code(module)

    on_exit(fn ->
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, file, beam)
    end)

    source = File.read!(Path.expand(relative, __DIR__))
    later = String.replace(source, ~r/\nend\s*\z/, "\n\n  def later_build?, do: true\nend\n")
    assert later != source
    capture_io(:stderr, fn -> Code.compile_string(later, Path.basename(relative)) end)
  end

  defp retry_now(db, retry) do
    :ok = DB.execute(db, "UPDATE pending_recognition SET nextAt=0 WHERE flagged=0")
    send(retry, :retry)
    :sys.get_state(retry, 30_000)
  end
end
