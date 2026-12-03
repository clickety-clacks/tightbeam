defmodule Tightbeam.OrgReferenceFenceDiagnosticsTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{DB, Org, Schema}

  @secret "secret-looking-release-detail"

  test "a fence cleanup exit reports a masked exception without its message" do
    assert_cleanup_exit("Elixir.ArgumentError", fn -> raise ArgumentError, @secret end)
  end

  test "a fence cleanup exit reports a masked native failure without its value" do
    assert_cleanup_exit("Elixir.MatchError", fn -> :erlang.error({:badmatch, @secret}) end)
  end

  test "an unrecognized error cannot inject a class or replace the cleanup exit" do
    for type <- [@secret, %{detail: @secret}] do
      assert_cleanup_exit("error", fn ->
        :erlang.error(%{__exception__: true, __struct__: type})
      end)
    end
  end

  test "a fence cleanup exit reports each returned release failure without its data" do
    assert_cleanup_exit("marker_failed", fn -> {:marker_failed, @secret} end)
    assert_cleanup_exit("denied", fn -> {:denied, @secret, @secret} end)
  end

  test "returned release failures are unchanged when cleanup succeeds" do
    db = database()

    for result <- [{:marker_failed, @secret}, {:denied, @secret, @secret}] do
      assert {:released, ^result} =
               Org.release_archetypes(db, ["fixture-archetype"], fn -> :prepared end, fn
                 :prepared -> result
               end)
    end
  end

  defp assert_cleanup_exit(release_class, release) do
    db = database()

    log =
      capture_log(fn ->
        assert {:noproc, _} =
                 catch_exit(
                   Org.release_archetypes(db, ["fixture-archetype"], fn -> :prepared end, fn
                     :prepared ->
                       GenServer.stop(db)
                       release.()
                   end)
                 )
      end)

    assert log =~ "release_archetypes: end_reference_fence failed"
    assert log =~ "(cleanup=exit, release=#{release_class})"
    refute log =~ @secret
    refute log =~ "fixture-archetype"
  end

  defp database do
    db = start_supervised!({DB, path: ":memory:", name: nil}, id: make_ref())
    :ok = Schema.ensure_all(db)
    db
  end
end
