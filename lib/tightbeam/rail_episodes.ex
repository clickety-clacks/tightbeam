defmodule Tightbeam.RailEpisodes do
  @moduledoc """
  THE single writer for malfunction-episode lifecycle (§A3/§B).

  Every open, attach and withdrawal is decided HERE, in one serialized process, in
  arrival order — never in SQL, never across a process gap. Two rounds of review died on
  the alternative: an ordering reconstructed after the fact from a cutoff read out of a
  table is always a window, and only the size of the window changes.

  The load-bearing property is WHEN the cutoff is minted. `decide` asks for a `position`
  BEFORE it runs a check; the actor's recovery hand-off arrives afterwards carrying it,
  and this process withdraws only episodes whose newest summons it holds as older than
  that position. So a verdict authorizes closing only what existed when its check
  STARTED: anything summoned during or after the check — fresh episode or attach onto an
  open one — is outside the authorized set by construction, however long the actor takes.
  A cutoff read after the verdict could always grow to include events the verdict never
  saw. This one cannot.

  Minting touches no episode state and is not an enforcement effect, which is what keeps
  `decide` effect-free (§B).

  Ordering state is `seq` plus the newest summons position per episode, held HERE. It is
  BOUNDED: an entry is pruned as soon as its episode is no longer open, whether it left by
  recovery, a ruling, or a waiver. The prune keys on the OPEN SET rather than on what a
  call happened to withdraw, and it runs at `evaluating` as well as at recovery — recovery
  only happens when something is open, so an externally adjudicated episode would never be
  forgotten if that were the only prune point.
  deliberately not in `lifecycle_events`: those are observability-only and never decision
  inputs (§E3), and reading them to decide a closure is the authority violation that sank
  the previous attempt. Episodes themselves stay durable in `decision_requests`.

  A restart empties the map, so every surviving episode reads as older than any later
  evaluation and the next healthy verdict closes it. That is the conservative direction
  and it is truthful: the episode really is older than the evaluation asking.

  The POSITION side of a restart needs its own guard, and does not get one for free. A
  position minted by a previous incarnation may still be held by a slow actor, and after a
  restart `seq` counts from zero again — so that stale number is not merely old, it is
  MEANINGLESS against the new sequence, and for some values it would authorize closing
  episodes summoned after the restart. Positions therefore carry the incarnation that
  minted them, and a recovery quoting a foreign one is a recorded no-op: recovery for that
  evaluation simply does not happen, exactly as when the writer is unavailable.
  """

  use GenServer
  require Logger

  alias Tightbeam.{DB, ErrorDiagnostic, Escalation, EventLog}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Mint the cutoff for one check-tier evaluation, or `nil` when there is nothing to close.

  `nil` means this statute has no open episode, so the evaluation carries no recovery and
  `to_close` stays empty — a healthy check with nothing outstanding schedules no work.
  """
  @type position :: {reference(), pos_integer()}

  @spec evaluating(DB.server(), String.t(), GenServer.server()) :: position() | nil
  def evaluating(db, statute, server \\ __MODULE__) do
    call(server, {:evaluating, db, statute}, fn ->
      unavailable(db, statute, "evaluating")
      nil
    end)
  end

  @doc "Hand a malfunction's summons to the writer. Fails soft: the deny never depends on it."
  @spec summon(DB.server(), map(), map(), map(), GenServer.server()) :: :ok
  def summon(db, call, statute, ctx, server \\ __MODULE__) do
    call(server, {:summon, db, call, statute, ctx}, fn ->
      unavailable(db, statute_name(statute), "summon")
      :ok
    end)
  end

  @doc "Hand recovery to the writer for a verdict minted at `position`."
  @spec recovered(DB.server(), String.t(), position(), GenServer.server()) :: :ok
  def recovered(db, statute, position, server \\ __MODULE__) do
    call(server, {:recovered, db, statute, position}, fn ->
      unavailable(db, statute, "recovered")
      :ok
    end)
  end

  @impl true
  def init(:ok) do
    Tightbeam.DB.owed_work()
    {:ok, %{incarnation: make_ref(), seq: 0, last_summon: %{}}}
  end

  @impl true
  def handle_call({:evaluating, db, statute}, _from, state) do
    state = %{state | seq: state.seq + 1}

    open = Escalation.open_episodes(db, statute)
    position = if open == [], do: nil, else: {state.incarnation, state.seq}

    # Also the prune point, and the LOAD-BEARING one. Recovery only runs when something is
    # open, so an episode adjudicated by a mind — which leaves the open set without the
    # writer touching it — would never be forgotten there: no episode open means no
    # recovery scheduled means no prune, forever. This read happens on EVERY check-tier
    # evaluation including the empty ones, so it is where a dead entry actually dies.
    {:reply, position, %{state | last_summon: prune(state.last_summon, statute, open)}}
  end

  def handle_call({:summon, db, call, statute, ctx}, _from, state) do
    state = %{state | seq: state.seq + 1}

    # Both outcomes stamp or skip inside this process, so an attach — which writes no
    # `decision_requests` row at all — is ordered exactly like a fresh open.
    state =
      case Escalation.summon(db, call, statute, ctx) do
        {:ok, id} -> put_in(state.last_summon[id], {statute_name(statute), state.seq})
        :error -> state
      end

    {:reply, :ok, state}
  end

  def handle_call({:recovered, db, statute, {incarnation, seq}}, _from, state)
      when incarnation == :erlang.map_get(:incarnation, state) do
    open = Escalation.open_episodes(db, statute)

    stale = Enum.filter(open, &(summon_seq(state, &1) < seq))

    :ok = Escalation.withdraw_episodes(db, stale, statute)

    {:reply, :ok, %{state | last_summon: prune(state.last_summon, statute, open -- stale)}}
  end

  # A position from a previous incarnation. Its `seq` is not old, it is meaningless — the
  # counter restarted — so comparing it would be arithmetic on two different sequences and
  # could authorize closing episodes summoned since the restart. Recovery for that
  # evaluation does not happen, and the skip is recorded like any other degraded pass.
  def handle_call({:recovered, db, statute, _foreign}, _from, state) do
    unavailable(db, statute, "recovered:foreign-incarnation")
    {:reply, :ok, state}
  end

  # The writer is a named child; calling it when it is absent must not raise into a call
  # path that has already decided its denial (§B). Degrading is recorded rather than
  # silent — the deny is unaffected either way, the summons fails soft exactly as an
  # unreachable owner does, and recovery simply does not happen this evaluation and
  # resumes when the writer returns.
  defp call(server, message, on_unavailable) do
    GenServer.call(server, message)
  catch
    :exit, reason ->
      Logger.warning("Rail episode writer call failed (#{exit_class(reason)})")
      on_unavailable.()
  end

  defp unavailable(db, statute, verb) do
    EventLog.lifecycle(db, "rail_episode_writer_unavailable", statute || "unknown", verb)
  rescue
    error ->
      Logger.warning(
        "Rail episode unavailability recording failed (#{ErrorDiagnostic.log_summary(:error, error)})"
      )

      :ok
  catch
    :exit, reason ->
      Logger.warning("Rail episode unavailability recording failed (#{exit_class(reason)})")
      :ok

    kind, reason ->
      Logger.warning(
        "Rail episode unavailability recording failed (#{ErrorDiagnostic.log_summary(kind, reason)})"
      )

      :ok
  end

  defp exit_class({reason, {GenServer, :call, _}}), do: exit_class(reason)
  defp exit_class(reason) when reason in [:noproc, :timeout, :normal], do: "exit/#{reason}"

  defp exit_class({exception, stacktrace}) when is_exception(exception) and is_list(stacktrace),
    do: ErrorDiagnostic.log_summary(:exit, exception)

  defp exit_class(reason), do: ErrorDiagnostic.log_summary(:exit, reason)

  defp summon_seq(state, id) do
    case Map.get(state.last_summon, id) do
      {_statute, seq} -> seq
      nil -> 0
    end
  end

  # Keeps the map bounded. Called wherever the writer has just read a statute's true open
  # set, and forgets everything of that statute's that is no longer in it — withdrawn by
  # recovery, ruled by a mind, or waived.
  #
  # The prune that matters runs at `evaluating`, NOT at recovery. Recovery only runs when
  # something is open, and an externally adjudicated episode has already left the open set
  # — so no episode open means no recovery scheduled means no prune, ever. Pruning only at
  # recovery is the one placement that cannot reach the leak it is meant to fix.
  defp prune(last_summon, statute, still_open) do
    keep = MapSet.new(still_open)

    Map.reject(last_summon, fn {id, {entry_statute, _seq}} ->
      entry_statute == statute and not MapSet.member?(keep, id)
    end)
  end

  defp statute_name(statute), do: Map.get(statute, :name) || Map.get(statute, "name")
end
