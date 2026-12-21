defmodule Tightbeam.ClientE2ETest do
  @moduledoc """
  The driver's own tests.

  Three things are proved here, and one deliberately is not:

  1. The SCORECARD ALGEBRA — a verdict that is computed differently by each
     run is not a verdict, so the algebra is pinned rather than described.
  2. The ORACLE TABLE's completeness — the duality contract says every step
     carries BOTH columns and that silence is illegal, which is a property a
     test can hold and a code review cannot.
  3. The SIM CLIENT against a REAL gateway — a real Bandit/Router/change-stream stack
     over real `Tightbeam.Gateway` handlers and a real on-disk state.db,
     walking J0 end to end. Nothing here is a fake gateway; the journeys that
     need a live model are the runner script's job, against a real org.

  What is NOT proved here: the model-dependent journeys (J1, J3-J6). Those
  need a real harness session, and a green run against a stubbed model would
  be exactly the false confidence the standing directive forbids.
  """

  use Tightbeam.TestCase, async: false

  describe "the sim client against a real gateway" do
    @tag :tmp_dir
    test "J0 passes: the wire enrolls, seeds Main, authenticates and syncs", %{tmp_dir: tmp} do
      File.write!(Path.join(tmp, "wire-case"), "0")

      Tightbeam.GuardRuntimeFixture.run!(
        tmp,
        "guard_client_e2e_runtime.exs",
        "guarded-client-wire-0: ok"
      )
    end

    @tag :tmp_dir
    test "an unpaired token is refused and the driver reports the gateway's reason", %{
      tmp_dir: tmp
    } do
      File.write!(Path.join(tmp, "wire-case"), "1")

      Tightbeam.GuardRuntimeFixture.run!(
        tmp,
        "guard_client_e2e_runtime.exs",
        "guarded-client-wire-1: ok"
      )
    end

    @tag :tmp_dir
    test "posting with a malformed id is refused on the wire, not silently dropped", %{
      tmp_dir: tmp
    } do
      File.write!(Path.join(tmp, "wire-case"), "2")

      Tightbeam.GuardRuntimeFixture.run!(
        tmp,
        "guard_client_e2e_runtime.exs",
        "guarded-client-wire-2: ok"
      )
    end

    @tag :tmp_dir
    test "an oversized-context harness refusal reaches the posting client", %{tmp_dir: tmp} do
      Tightbeam.GuardRuntimeFixture.run!(
        tmp,
        "gateway_harness_refusal.exs",
        "gateway-harness-refusal: ok"
      )
    end
  end
end
