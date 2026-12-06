defmodule Tightbeam.Schema.RestorationTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Tightbeam.DB
  alias Tightbeam.Schema.Restoration

  test "successful restoration preserves the migration result and runs once" do
    result = {:error, %DB.Error{message: "fixture-secret-primary"}}
    restore = fn -> send(self(), :restored) end

    assert Restoration.run(:fixture_migration, fn -> result end, restore) == result
    assert_received :restored
    refute_received :restored

    assert_raise DB.Error, "fixture-secret-primary", fn ->
      Restoration.run(:fixture_migration, fn -> raise elem(result, 1) end, restore)
    end

    assert_received :restored
    refute_received :restored
  end

  test "a restoration exception still wins and logs only the operation and classes" do
    primary = %DB.Error{message: "fixture-secret-primary"}

    for migration <- [fn -> {:error, primary} end, fn -> raise primary end] do
      log =
        capture_log(fn ->
          assert_raise ArgumentError, "fixture-secret-cleanup", fn ->
            Restoration.run(:fixture_migration, migration, fn ->
              raise ArgumentError, "fixture-secret-cleanup"
            end)
          end
        end)

      assert log =~
               "fixture_migration PRAGMA restoration failed: ArgumentError (replaced Tightbeam.DB.Error)"

      refute log =~ "fixture-secret"
    end
  end

  test "a failed restoration result match still wins without logging its value" do
    primary = %DB.Error{message: "fixture-secret-primary"}
    cleanup_result = {:error, "fixture-secret-pragma"}

    log =
      capture_log(fn ->
        error =
          assert_raise MatchError, fn ->
            Restoration.run(:fixture_migration, fn -> raise primary end, fn ->
              :ok = cleanup_result
            end)
          end

        assert error.term == cleanup_result
      end)

    assert log =~
             "fixture_migration PRAGMA restoration failed: MatchError (replaced Tightbeam.DB.Error)"

    refute log =~ "fixture-secret"
  end
end
