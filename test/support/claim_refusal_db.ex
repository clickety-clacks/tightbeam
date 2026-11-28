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

  def handle_call(
        {:transaction_then, prepare, after_commit, [rollback_receipt: true] = opts},
        _from,
        state
      ) do
    injected = fn txn ->
      result = prepare.(txn)

      case result do
        {:ok, %{seq: seq}} ->
          [[session_key]] = DB.Txn.q(txn, "SELECT sessionKey FROM turns WHERE seq=?1", [seq])

          case {session_key == state.session_key, state.mode} do
            {true, :local} ->
              raise Tightbeam.Ledger.ClaimRejected,
                seq: seq,
                reason: %RuntimeError{message: "benign fixture claim refusal"}

            {true, mode} when mode in [:uncertain_queued, :failed_fence] ->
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
    {:reply, reply, state}
  end

  def handle_call(request, _from, state),
    do: {:reply, GenServer.call(state.db, request, :infinity), state}
end
