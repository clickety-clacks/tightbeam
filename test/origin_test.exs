defmodule Tightbeam.OriginTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.Origin

  test "parse and class read the closed class set structurally" do
    assert Origin.parse("user:carla") == {:user, "carla"}
    assert Origin.parse("agent:reviewer") == {:agent, "reviewer"}
    assert Origin.parse("process:tightbeam") == {:process, "tightbeam"}
    assert Origin.parse("remedy:review-before-merge") == {:remedy, "review-before-merge"}

    # The identifier keeps its own colons — sessionKeys are colon-shaped.
    assert Origin.parse("agent:main:clawline:carla:main") == {:agent, "main:clawline:carla:main"}

    assert Origin.class("user:carla") == "user"
    assert Origin.class("remedy:r") == "remedy"

    for bad <- ["", "carla", "user:", ":carla", "operator:carla", nil, 7] do
      assert Origin.parse(bad) == :malformed, inspect(bad)
      assert Origin.class(bad) == nil, inspect(bad)
    end
  end

  test "started_by collapses every class onto the wire's three-way axis" do
    assert Origin.started_by("user:carla") == "user"
    assert Origin.started_by("agent:reviewer") == "agent"

    # Automation and rail remedies are both the substrate standing a session
    # up: nobody in the org asked for it, so the client hides it until adopted.
    assert Origin.started_by("process:tightbeam") == "substrate"
    assert Origin.started_by("remedy:review-before-merge") == "substrate"
  end

  # Forwards Origin's own warnings to the test process. Erlang logger handlers
  # run in the process that logs, so the message is in the test's mailbox before
  # `started_by/1` returns: no capture window decides the outcome, and other
  # processes' log lines cannot reach the assertion.
  defmodule WarningForward do
    def log(%{level: :warning, meta: %{mfa: {Tightbeam.Origin, _, _}}} = event, config) do
      send(config.config.test, {:origin_warning, message(event.msg)})
    end

    def log(_event, _config), do: :ok

    defp message({:string, chardata}), do: IO.chardata_to_string(chardata)

    defp message({format, args}) when is_list(args),
      do: format |> :io_lib.format(args) |> IO.chardata_to_string()

    defp message(other), do: inspect(other)
  end

  test "an origin outside the class set classifies substrate and warns once" do
    key = {Origin, :warned_unclassified}
    previous = :persistent_term.get(key, false)
    handler = :"origin_warning_#{System.unique_integer([:positive])}"

    :ok = :logger.add_handler(handler, WarningForward, %{level: :all, config: %{test: self()}})

    on_exit(fn ->
      :logger.remove_handler(handler)
      :persistent_term.put(key, previous)
    end)

    :persistent_term.put(key, false)

    assert Origin.started_by("operator:carla") == "substrate"
    assert_received {:origin_warning, warning}
    assert warning =~ ~s(session origin "operator:carla" is outside the closed class set)

    for bad <- ["operator:carla", "", "user:", nil, 7] do
      assert Origin.started_by(bad) == "substrate"
    end

    refute_received {:origin_warning, _}
  end
end
