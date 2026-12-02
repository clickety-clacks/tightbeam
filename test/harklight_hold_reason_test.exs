defmodule Tightbeam.HarklightHoldReasonTest do
  use ExUnit.Case, async: true

  alias Tightbeam.HarklightHoldReason

  test "legacy rows give the same holds as current reason codes" do
    cases = [
      {nil, 1, "listener_stopped: reason_code=identity_revoked", :identity_revoked},
      {nil, 1, "listener_stopped: reason_code=identity_revoked | LISTEN attempt",
       :identity_revoked},
      {nil, 1, "listener_stopped: reason_code=feed_refused | agent feed closed: revoked",
       :identity_revoked},
      {nil, 1, "LISTEN: AGENT FEED CLOSED: REVOKED", :identity_revoked},
      {nil, 1, "diagnostic: REASON-CODE=IDENTITY-REVOKED", :identity_revoked},
      {nil, 1, "agent feed closed: revoked\0suffix", :identity_revoked},
      {nil, 1, "reason_code=identity_revoked\0suffix", :identity_revoked},
      {nil, 1, "prefix\0agent feed closed: revoked", nil},
      {nil, 1, "prefix\0reason_code=identity_revoked", nil},
      {nil, 1, "reason\0code=identity_revoked", nil},
      {nil, 0, "agent feed closed: revoked", nil},
      {nil, 1, "listener_stopped: reason_code=feed_refused", nil},
      {nil, 1, "agent feed closed: subscription expired", nil},
      {nil, 1, nil, nil},
      {"harklight_first_open_pending", 0, nil, :first_open_pending},
      {"harklight_pending_open_stopped", 1, "agent feed closed: revoked", :pending_open_stopped}
    ]

    for {choice, recorded, last_error, expected} <- cases do
      assert HarklightHoldReason.from_record(choice, recorded, last_error) == expected,
             "unexpected hold for #{inspect({choice, recorded, last_error})}"
    end
  end
end
