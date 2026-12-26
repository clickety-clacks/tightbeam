# The harklight area: the Harklight compatibility harness (compat/harklight)
# run against the package under test, a real published Harklight Server and
# the harklight-agent bundled in the package. Each operation the harness
# proves is one result row (see Tightbeam.E2E.Harklight). Each scenario
# brings up its own Server and gateways. Run them serially so their
# startup work does not contend with the gateway's Pi preflight.
#
# A test that times out or dies before its rows are written is still
# recorded, as a failed row for the whole run (Tightbeam.E2E.Recorder).

defmodule Tightbeam.E2E.HarklightCompatTest do
  use Tightbeam.E2E.Case, area: "harklight", legs: :none, async: false

  @moduletag per_check: "compat"
  @moduletag timeout: 90 * 60_000

  test "compatibility set" do
    Tightbeam.E2E.Harklight.run("compat") |> Tightbeam.E2E.Harklight.assert_passed()
  end
end

# The long scenarios (`run.sh --scenario NAME`): quiet-conversations is the
# listener test from the listener stopgap; shared-feed is the one stream per
# account; direct-sends is what a session sends with its own harklight-agent;
# setup-naming connects Tightbeam to a self-hosted Server through browser
# setup; accounts is another person's account and reset recovery;
# decision-relay is the decision-request relay round trip.
# A scenario this checkout's harness does not offer is reported not
# run. Add a scenario here when compat/harklight gains one.
for {scenario, module} <- [
      {"quiet-conversations", Tightbeam.E2E.HarklightQuietConversationsTest},
      {"shared-feed", Tightbeam.E2E.HarklightSharedFeedTest},
      {"agent-stderr", Tightbeam.E2E.HarklightAgentStderrTest},
      {"pending-answer", Tightbeam.E2E.HarklightPendingAnswerTest},
      {"briefing-lifecycle", Tightbeam.E2E.HarklightBriefingLifecycleTest},
      {"direct-sends", Tightbeam.E2E.HarklightDirectSendsTest},
      {"refused-receipt", Tightbeam.E2E.HarklightRefusedReceiptTest},
      {"threads", Tightbeam.E2E.HarklightThreadsTest},
      {"display-names", Tightbeam.E2E.HarklightDisplayNamesTest},
      {"setup-naming", Tightbeam.E2E.HarklightSetupNamingTest},
      {"accounts", Tightbeam.E2E.HarklightAccountsTest},
      {"decision-relay", Tightbeam.E2E.HarklightDecisionRelayTest}
    ] do
  defmodule module do
    use Tightbeam.E2E.Case, area: "harklight", legs: :none, async: false

    @moduletag per_check: scenario
    # A long scenario waits out Tightbeam's quiet period more than once.
    @moduletag timeout: 90 * 60_000
    @scenario scenario

    test "scenario #{scenario}" do
      Tightbeam.E2E.Harklight.run(@scenario) |> Tightbeam.E2E.Harklight.assert_passed()
    end
  end
end
