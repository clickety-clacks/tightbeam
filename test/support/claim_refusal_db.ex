defmodule Tightbeam.ClaimRefusalDB do
  @moduledoc false
  use GenServer
  alias Tightbeam.DB

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  def init(opts), do: {:ok, Map.new(opts) |> Map.put_new(:mode, :local)}

  def handle_call({:mode, mode}, _from, state),
    do: {:reply, :ok, state |> Map.put(:mode, mode) |> Map.delete(:fence_blocked)}

  def handle_call({:transaction, _callback}, _from, %{fence_blocked: true} = state),
    do: {:reply, {:error, %DB.Error{message: "benign fixture unusable writer fence"}}, state}

  def handle_call({:transaction, callback}, _from, %{awaiting_readback: true} = state) do
    result = GenServer.call(state.db, {:transaction, callback}, :infinity)
    reply = if result == {:ok, :not_committed}, do: {:ok, :inconclusive_head}, else: result
    {:reply, reply, Map.delete(state, :awaiting_readback)}
  end

  def handle_call({:transaction, callback}, _from, %{mode: :inconclusive} = state) do
    result = GenServer.call(state.db, {:transaction, callback}, :infinity)

    reply =
      case result do
        {:ok, seq} when is_integer(seq) ->
          case DB.query(
                 state.db,
                 "SELECT sessionKey FROM turns WHERE seq=?1 AND status='queued'",
                 [seq]
               ) do
            {:ok, [[key]]} when key == state.session_key ->
              {:ok,
               {:inconclusive, seq, "benign fixture inconclusive head; requires reconciliation"}}

            _ ->
              result
          end

        _ ->
          result
      end

    {:reply, reply, state}
  end

  def handle_call(
        {:transaction_then, prepare, after_commit, [rollback_receipt: true] = opts},
        _from,
        state
      ) do
    injected = fn txn ->
      result = prepare.(txn)

      # With follow-up data rows on, the seam wraps the claim's value for
      # recording; the claim itself is the same, so inject on that value.
      claimed =
        case result do
          %Tightbeam.Recognition.Owed{value: value} -> value
          value -> value
        end

      case claimed do
        {:ok, %{seq: seq}} ->
          [[session_key]] = DB.Txn.q(txn, "SELECT sessionKey FROM turns WHERE seq=?1", [seq])

          case {session_key == state.session_key, state.mode} do
            {true, mode}
            when mode in [:captured_start, :captured_wrong_assignment, :captured_wrong_seq] ->
              [[assignment_id]] =
                DB.Txn.q(txn, "SELECT assignmentId FROM turns WHERE seq=?1", [seq])

              Tightbeam.Ledger.admit_assignment_start_in_txn(txn, seq, fn _txn, _seq ->
                raise Tightbeam.RowReactions.CapturedAssignmentStartInvalid,
                  assignment_id:
                    if(mode == :captured_wrong_assignment,
                      do: "not-the-selected-assignment",
                      else: assignment_id
                    ),
                  selected_turn_seq: if(mode == :captured_wrong_seq, do: seq + 1, else: seq),
                  historical_source_seq: seq + 100,
                  reason: :benign_fixture_refusal
              end)

            {true, :local} ->
              raise Tightbeam.Ledger.ClaimRejected,
                seq: seq,
                reason: %RuntimeError{message: "benign fixture claim refusal"}

            {true, mode}
            when mode in [:uncertain_queued, :failed_fence, :inconclusive_readback] ->
              DB.Txn.q(txn, "ROLLBACK")

              raise Tightbeam.Ledger.ClaimRejected,
                seq: seq,
                reason: %RuntimeError{message: "benign fixture unconfirmed rollback"}

            {true, :uncertain_committed} ->
              DB.Txn.q(txn, "COMMIT")
              raise "benign fixture unconfirmed commit"

            {true, :shared} ->
              raise ArgumentError, "benign fixture shared callback failure"

            _ ->
              result
          end

        _ ->
          result
      end
    end

    reply = GenServer.call(state.db, {:transaction_then, injected, after_commit, opts}, :infinity)
    state = if state.mode == :failed_fence, do: Map.put(state, :fence_blocked, true), else: state

    state =
      if state.mode == :inconclusive_readback,
        do: Map.put(state, :awaiting_readback, true),
        else: state

    {:reply, reply, state}
  end

  def handle_call(request, _from, state),
    do: {:reply, GenServer.call(state.db, request, :infinity), state}
end
