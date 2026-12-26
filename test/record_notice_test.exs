defmodule Tightbeam.RecordNoticeTest do
  @moduledoc """
  Proofs for `EventLog.notice/5` (operator rulings 2026-08-03).

  The bias being corrected: `[adapter recovered]` reached the chat while
  `adapter_down` reached a table no client reads. A notice is ONE call that
  records and tells, so a caller cannot record without having decided who
  hears it — and what it tells rides the ordinary message path, so it both
  reaches the change stream live and replays from history.
  """
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{DB, EventLog, Model, Org, Projection}
  alias Tightbeam.Firehose.Hub

  setup do
    db = :"notice_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    :ok = ensure_all_schemas(db)

    :ok = DB.execute(db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla',0,1)")

    create_session(db, Org.personal_session_key("carla"), "Main")
    create_session(db, "work", "Work")

    %{db: db, main: Org.personal_session_key("carla")}
  end

  defp create_session(db, session_key, display_name) do
    Org.create(db, %{
      session_key: session_key,
      display_name: display_name,
      kind: if(session_key == Org.personal_session_key("carla"), do: "main", else: "custom"),
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("claude-fable-5")
    })
  end

  # Follow the owner's change stream, as a connected client does.
  defp watch(db) do
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: false})
    hub
  end

  defp await_message_notice(hub) do
    receive do
      {:firehose_notice, notice} ->
        Hub.delivered(hub, self())

        if notice["class"] == "message.created",
          do: notice,
          else: await_message_notice(hub)
    after
      1_000 -> flunk("no message.created notice arrived")
    end
  end

  defp refute_message_notice(hub) do
    _ = Hub.connection_stats(hub, self())
    refute_received {:firehose_notice, %{"class" => "message.created"}}
  end

  defp lifecycle_kinds(db), do: db |> EventLog.lifecycle_events() |> Enum.map(& &1.kind)

  ## The record and the message are one act

  test "a session audience gets the row, the stored marker, and a live notice", ctx do
    hub = watch(ctx.db)

    :ok =
      EventLog.notice(ctx.db, "adapter_down", "claude:shared@testhost", "{:acp_exit, 137}",
        audience: {:session, "work"},
        attention: :normal,
        message: "[adapter down]\n\nThe engine stopped."
      )

    assert [
             %{
               kind: "adapter_down",
               subject: "claude:shared@testhost",
               detail: "{:acp_exit, 137}"
             }
           ] =
             EventLog.lifecycle_events(ctx.db)

    assert [marker] = Projection.list_after(ctx.db, "work", nil, 10)
    assert marker.content == "[adapter down]\n\nThe engine stopped."
    assert marker.sender == "process:tightbeam"
    assert marker.role == "assistant"
    assert marker.attention_tier == 0

    notice = await_message_notice(hub)
    assert notice["refs"]["messageId"] == marker.id
    assert notice["refs"]["sessionKey"] == "work"
    assert notice["payload"]["content"] == "[adapter down]\n\nThe engine stopped."
    assert notice["payload"]["attentionTier"] == 0
  end

  test "a caller transaction commits the marker before its notice is published", ctx do
    hub = watch(ctx.db)

    assert {:ok, plan} =
             DB.transaction(ctx.db, fn txn ->
               plan =
                 EventLog.notice_in_txn(
                   txn,
                   "wake_failed_delivery",
                   "w_failed",
                   "target_retired",
                   audience: {:session, "work"},
                   attention: :normal,
                   message: "[wake failed]\n\nThe target retired before delivery."
                 )

               refute_received {:firehose_notice, %{"class" => "message.created"}}
               plan
             end)

    assert [%{kind: "wake_failed_delivery", subject: "w_failed"}] =
             EventLog.lifecycle_events(ctx.db)

    assert [marker] = Projection.list_after(ctx.db, "work", nil, 10)
    assert [{"work", "carla", seq}] = plan
    assert seq == marker.seq

    notice = await_message_notice(hub)
    assert notice["refs"]["messageId"] == marker.id
    assert [%{kind: "wake_failed_delivery"}] = EventLog.lifecycle_events(ctx.db)
    assert [^marker] = Projection.list_after(ctx.db, "work", nil, 10)
  end

  test "a record-only transaction notice has an empty plan and no message", ctx do
    assert {:ok, []} =
             DB.transaction(ctx.db, fn txn ->
               EventLog.notice_in_txn(
                 txn,
                 "wake_failed_delivery",
                 "w_record_only",
                 "target_missing",
                 audience: :record_only
               )
             end)

    assert [%{kind: "wake_failed_delivery"}] = EventLog.lifecycle_events(ctx.db)
    assert Projection.list_after(ctx.db, "work", nil, 10) == []
  end

  test "a retired transaction audience stores one marker with an empty plan", ctx do
    Org.retire(ctx.db, "work", "user:carla", 1_000)

    assert {:ok, []} =
             DB.transaction(ctx.db, fn txn ->
               EventLog.notice_in_txn(
                 txn,
                 "wake_failed_delivery",
                 "w_inactive",
                 "target_retired",
                 audience: {:session, "work"},
                 attention: :normal,
                 message: "[wake failed]\n\nThe target retired before delivery."
               )
             end)

    assert [%{kind: "wake_failed_delivery"}] = EventLog.lifecycle_events(ctx.db)

    assert [marker] = Projection.list_after(ctx.db, "work", nil, 10)
    assert marker.sender == "process:tightbeam"
    assert marker.content == "[wake failed]\n\nThe target retired before delivery."
  end

  test "the same notice replays to a client that reconnects after it", ctx do
    :ok =
      EventLog.notice(ctx.db, "adapter_down", "claude:shared@testhost", "died",
        audience: {:session, "work"},
        attention: :normal,
        message: "[adapter down]\n\nThe engine stopped."
      )

    # Nobody was watching. Replay is the other half of the ruling: the same
    # stored rows a reconnecting client reads back from history.
    assert [replayed] = Projection.list_after(ctx.db, "work", nil, 501, 0)
    assert replayed.content == "[adapter down]\n\nThe engine stopped."
    assert replayed.sender == "process:tightbeam"
    assert replayed.attention_tier == 0
  end

  ## operator ruling 2: no session is a log line, never a mailbox

  test "an audience with no session is logged and nothing is conjured for it", ctx do
    log =
      capture_log(fn ->
        :ok =
          EventLog.notice(ctx.db, "adapter_down", "claude:shared@ghosthost", "died",
            audience: {:session, "no-such-session"},
            attention: :normal,
            message: "[adapter down]\n\nThe engine stopped."
          )
      end)

    assert log =~ "adapter_down"
    assert log =~ "no-such-session"
    assert log =~ "no active session"

    # The record still landed — the row is unconditional.
    assert lifecycle_kinds(ctx.db) == ["adapter_down"]

    # …and no session, no message, was created on demand.
    assert Org.get(ctx.db, "no-such-session") == nil
    assert Projection.list_after(ctx.db, "no-such-session", nil, 10) == []
  end

  test "a retired session is not an audience", ctx do
    Org.retire(ctx.db, "work", "user:carla", 1_000)

    capture_log(fn ->
      :ok =
        EventLog.notice(ctx.db, "adapter_down", "claude:shared@testhost", "died",
          audience: {:session, "work"},
          attention: :normal,
          message: "[adapter down]\n\nThe engine stopped."
        )
    end)

    assert lifecycle_kinds(ctx.db) == ["adapter_down"]
    assert Projection.list_after(ctx.db, "work", nil, 10) == []
  end

  ## Audiences

  test "an ambient audience lands in the named owner's main session", ctx do
    :ok =
      EventLog.notice(ctx.db, "endpoint_not_provisioned", "worker1", "ssh refused",
        audience: {:ambient, "carla"},
        attention: :low,
        message: "[host unreachable]\n\nworker1 did not answer."
      )

    assert [marker] = Projection.list_after(ctx.db, ctx.main, nil, 10)
    assert marker.content =~ "worker1 did not answer"
    assert Projection.list_after(ctx.db, "work", nil, 10) == []
  end

  test "several halted sessions share one record and each get their own marker", ctx do
    create_session(ctx.db, "second", "Second")

    :ok =
      EventLog.notice(ctx.db, "adapter_down", "claude:shared@testhost", "died",
        audience: {:sessions, ["work", "second"]},
        attention: :normal,
        message: "[adapter down]\n\nThe engine stopped."
      )

    # ONE event, several affected readers — not one row per reader.
    assert lifecycle_kinds(ctx.db) == ["adapter_down"]
    assert [_] = Projection.list_after(ctx.db, "work", nil, 10)
    assert [_] = Projection.list_after(ctx.db, "second", nil, 10)
  end

  test "a caller-owned notice publishes only after commit and rolls back as one act", ctx do
    hub = watch(ctx.db)

    assert {:error, %RuntimeError{message: "abort notice"}} =
             DB.transaction(ctx.db, fn txn ->
               EventLog.notice_in_txn(txn, "probe", "rolled-back", "detail",
                 audience: {:session, "work"},
                 attention: :high,
                 message: "[rolled back]\n\nThis must not survive."
               )

               raise "abort notice"
             end)

    assert EventLog.lifecycle_events(ctx.db) == []
    assert Projection.list_after(ctx.db, "work", nil, 10) == []
    refute_message_notice(hub)

    assert {:ok, _publication} =
             DB.transaction(ctx.db, fn txn ->
               EventLog.notice_in_txn(txn, "probe", "committed", "detail",
                 audience: {:session, "work"},
                 attention: :high,
                 message: "[committed]\n\nPublish after commit."
               )
             end)

    assert [_marker] = Projection.list_after(ctx.db, "work", nil, 10)

    notice = await_message_notice(hub)
    assert notice["payload"]["content"] == "[committed]\n\nPublish after commit."
  end

  test "record_only writes the row and interrupts nobody", ctx do
    hub = watch(ctx.db)

    :ok =
      EventLog.notice(ctx.db, "condition_fact_filed", "17", "kind=quota-recovered",
        audience: :record_only
      )

    assert lifecycle_kinds(ctx.db) == ["condition_fact_filed"]
    assert Projection.list_after(ctx.db, "work", nil, 10) == []
    assert Projection.list_after(ctx.db, ctx.main, nil, 10) == []
    refute_message_notice(hub)
  end

  ## Attention — one vocabulary, extended downward

  test "low, normal and high are the same vocabulary the agent elects over", ctx do
    for {attention, tier} <- [low: -1, normal: 0, high: 1] do
      :ok =
        EventLog.notice(ctx.db, "probe", to_string(attention), nil,
          audience: {:session, "work"},
          attention: attention,
          message: "[#{attention}]\n\nbody"
        )

      assert %{attention_tier: ^tier} =
               ctx.db |> Projection.list_after("work", nil, 10) |> List.last()

      assert Projection.attention_name(tier) == to_string(attention)
    end
  end

  test "a caller with an audience cannot record without electing attention or writing the line",
       ctx do
    assert_raise KeyError, fn ->
      EventLog.notice(ctx.db, "probe", "s", nil, audience: {:session, "work"}, attention: :low)
    end

    assert_raise KeyError, fn ->
      EventLog.notice(ctx.db, "probe", "s", nil, audience: {:session, "work"}, message: "x")
    end

    assert_raise KeyError, fn ->
      EventLog.notice(ctx.db, "probe", "s", nil, attention: :low, message: "x")
    end

    # None of the refusals left a half-written record behind.
    assert EventLog.lifecycle_events(ctx.db) == []
  end
end
