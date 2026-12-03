defmodule Tightbeam.OrgReferenceFenceDiagnosticsTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{DB, Org, Schema}

  test "a fence cleanup exit reports the masked release error without its message" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    release_detail = "secret-looking-release-detail"

    log =
      capture_log(fn ->
        assert {:noproc, _} =
                 catch_exit(
                   Org.release_archetypes(db, ["fixture-archetype"], fn -> :prepared end, fn
                     :prepared ->
                       GenServer.stop(db)
                       raise ArgumentError, release_detail
                   end)
                 )
      end)

    assert log =~ "release_archetypes: end_reference_fence failed"
    assert log =~ "cleanup=exit"
    assert log =~ "release=Elixir.ArgumentError"
    refute log =~ release_detail
    refute log =~ "fixture-archetype"
  end
end
