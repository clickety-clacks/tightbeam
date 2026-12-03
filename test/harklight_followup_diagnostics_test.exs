defmodule Tightbeam.HarklightFollowupDiagnosticsTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{
    DB,
    HarklightAgentActions,
    HarklightBounces,
    HarklightFailures,
    HarklightItemIds,
    HarklightReceipts,
    HarklightSend
  }

  test "Harklight database diagnostics preserve conservative fallbacks and omit binds" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    marker = "private-harklight-handle"

    log =
      capture_log(fn ->
        assert {:error, "harklight_item_id_unavailable"} =
                 HarklightItemIds.resolve(db, %{
                   handle: marker,
                   sender_id: "sender",
                   message_id: "item"
                 })

        assert {:ok, true} = HarklightBounces.ack_owed(db)

        assert {:error, "harklight_recovery_guard_unavailable"} =
                 HarklightFailures.guarded_attempt(db, marker, :automatic, fn ->
                   flunk("Agent ran without an operation guard")
                 end)

        assert {:error, "Tightbeam could not read the saved Harklight operation."} =
                 HarklightReceipts.settle_paused(db, "session", marker, [])
      end)

    for step <- [
          "item ID lookup",
          "bounce pending acknowledgment lookup",
          "operation guard acquisition",
          "receipt saved operation lookup"
        ] do
      assert log =~ "Harklight #{step} failed (sqlite_missing_table)"
    end

    refute log =~ marker
  end

  test "native read retains its origin refusal and keeps the handle out of the diagnostic" do
    {db, session} = local_origin()
    marker = "private-native-action-handle"
    assert :ok = DB.execute(db, "DROP TABLE harklight_wake_handles")

    call = %{
      session_key: session.session_key,
      principal: {:session, session.session_key},
      transport_session_key: session.session_key,
      params: %{handle: marker}
    }

    log =
      capture_log(fn ->
        assert %{
                 outcome: "refused",
                 code: "harklight_origin_unavailable",
                 reason: "This session has no active Harklight origin on this host."
               } = HarklightAgentActions.read(db, call)
      end)

    assert log =~ "Harklight action origin lookup failed (sqlite_missing_table)"
    refute log =~ marker
  end

  test "item page failures keep the exception class without the exception message" do
    marker = "private Harklight page contents"

    log =
      capture_log(fn ->
        assert {:error, "harklight_messages_unavailable"} =
                 HarklightItemIds.read_sent(fn ["messages"] -> raise marker end, [], &Kernel.++/2)
      end)

    assert log =~ "Harklight item ID page read failed (RuntimeError)"
    refute log =~ marker
  end

  test "receipt invocations preserve pending on exceptions and exits without exposing terms" do
    marker = "private Harklight invocation contents"

    for {runner, class} <- [
          {fn _ -> raise marker end, "RuntimeError"},
          {fn _ -> exit({:runner_exit, marker}) end, "exit, tuple error"}
        ] do
      log =
        capture_log(fn ->
          assert {:error, :pending} =
                   HarklightReceipts.recover_operation(
                     runner,
                     ["receipt", "--item-id", marker],
                     "operation",
                     "journal",
                     ["receipt"]
                   )
        end)

      assert log =~ "Harklight receipt Agent invocation failed (#{class})"
      refute log =~ marker
    end
  end

  test "Progress keeps the FYI fallback and logs only actual capability probe failures" do
    {db, session} = local_origin()
    marker = "private-probe-content"

    call = %{
      session_key: session.session_key,
      principal: {:session, session.session_key},
      transport_session_key: session.session_key,
      params: %{
        harklight_session: "new",
        title: "Progress update",
        sender_id: "sender",
        progress: 42,
        progress_stage: "Review"
      }
    }

    for {probe, expected} <- [
          {fn -> {"unknown option --local", 2} end, nil},
          {fn -> {JSON.encode!(%{cli_features: %{progress_kind: false}}), 0} end, nil},
          {fn -> {marker, 9} end, "Agent capabilities probe failed (exit status 9)"},
          {fn -> {marker, 0} end, "Agent capabilities decoding failed"},
          {fn -> raise marker end, "Agent capabilities probe failed (RuntimeError)"}
        ] do
      runner = fn
        ["journal-id"] ->
          {JSON.encode!(%{kind: "journal", journal_id: "probe-journal"}), 0}

        ["capabilities", "--local"] ->
          probe.()

        ["send", "--prepare", "--op-id", _key | args] ->
          assert ["--type", "fyi"] in Enum.chunk_every(args, 2, 1, :discard)
          {"Agent refused the prepared send", 2}
      end

      log =
        capture_log(fn ->
          assert %{
                   outcome: "refused",
                   code: "harklight_refused",
                   reason: "The message was not sent. Agent refused the prepared send"
                 } =
                   HarklightSend.send_request(db, call, runner: runner)
        end)

      if expected, do: assert(log =~ expected), else: refute(log =~ "Agent capabilities")
      refute log =~ marker
    end
  end

  defp local_origin do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = ensure_all_schemas(db)

    assert {:ok, []} =
             DB.query(
               db,
               "INSERT INTO users(userId,isAdmin,creationKind,createdAt) VALUES('owner',0,'admin_add',1)"
             )

    {db, ensure_main_session(db, "owner")}
  end
end
