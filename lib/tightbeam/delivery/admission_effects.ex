defmodule Tightbeam.Delivery.AdmissionEffects do
  @moduledoc false

  alias Tightbeam.{DB, Harness, HarnessProcess}

  defdelegate prompt_message_result_in_txn(txn, input), to: Tightbeam.Projection
  defdelegate append_in_txn(txn, input), to: Tightbeam.Projection
  defdelegate personal_session_key(user), to: Tightbeam.Org

  defdelegate sync_attempt_turn_in_txn(txn, source_id),
    to: Tightbeam.HarnessRecoveryNotice

  defdelegate publish_message_in_txn(txn, target, message),
    to: Tightbeam.Firehose.Publisher,
    as: :message_in_txn

  def unresponsive_reason_in_txn(txn, target) do
    case DB.Txn.q(txn, "SELECT harness,host FROM sessions WHERE sessionKey=?1", [target]) do
      [[harness, host]] ->
        # A retained Antigravity session may still have a park fence while the
        # adapter is disabled. Sender feedback reads that durable state.
        module =
          if harness == Atom.to_string(Tightbeam.Harness.Antigravity.id()),
            do: Tightbeam.Harness.Antigravity,
            else: Harness.parse!(harness)

        parked? = HarnessProcess.parked_in_txn?(txn, {module.id(), "shared", host})

        # Incident membership is a snapshot of affected sessions, not a hold.
        # A rate-limit incident establishes the adapter park fence that stops turns.
        incident_hold? =
          parked? and
            DB.Txn.q(
              txn,
              "SELECT 1 FROM harness_health_incidents WHERE harness=?1 AND host=?2 AND failureClass='rate-limit-dead' AND state='open' LIMIT 1",
              [harness, host]
            ) != []

        cond do
          incident_hold? ->
            "the recipient is held by a harness incident"

          parked? ->
            "the recipient's harness is parked"

          Tightbeam.Application.draining?() ->
            "the recipient is not admitting turns"

          true ->
            nil
        end

      _ ->
        nil
    end
  end
end
