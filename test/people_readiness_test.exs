defmodule Tightbeam.PeopleReadinessTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog
  alias Tightbeam.PeopleReadiness

  @unavailable %{
    code: "people_readiness_unavailable",
    message: "people queue readiness is restarting"
  }

  test "an unexpected subscription exit retains the exception class without the reason payload" do
    broker_for_subscription(fn _from ->
      exit({%RuntimeError{message: "private subscription data"}, []})
    end)

    log =
      capture_log(fn ->
        assert PeopleReadiness.wait(5_000, fn -> flunk("subscription failed") end) == @unavailable
      end)

    assert log =~ "People readiness broker subscription failed (RuntimeError)"
    refute log =~ "private subscription data"
  end

  test "normal shutdown during subscription keeps the unavailable response quiet" do
    broker_for_subscription(fn _from -> exit({:shutdown, "fixture details"}) end)

    log =
      capture_log(fn ->
        assert PeopleReadiness.wait(5_000, fn -> flunk("subscription failed") end) == @unavailable
      end)

    refute log =~ "People readiness broker"
  end

  test "an abnormal broker exit after subscription retains its cause" do
    broker =
      broker_for_subscription(fn from ->
        GenServer.reply(from, :ok)
        receive do: (:never -> :ok)
      end)

    log =
      capture_log(fn ->
        assert PeopleReadiness.wait(5_000, fn ->
                 Process.exit(broker, :kill)
                 %{records: []}
               end) == @unavailable
      end)

    assert log =~ "People readiness broker wait failed (killed)"
  end

  defp broker_for_subscription(reply) do
    broker =
      spawn(fn ->
        receive do
          {:"$gen_call", from, {:subscribe, _ref}} -> reply.(from)
        end
      end)

    on_exit(fn -> Process.exit(broker, :kill) end)
    Process.register(broker, PeopleReadiness)
    broker
  end
end
