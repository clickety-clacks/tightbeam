defmodule Tightbeam.TestCaseSyncTest do
  # Asks for async on purpose. The shared harness must still run this module in
  # ExUnit's sync phase. Run async, its whole-env revert at teardown would undo
  # changes made by tests running at the same time.
  use Tightbeam.TestCase, async: true

  test "the shared harness runs its users in the sync phase", context do
    refute context.async
  end
end
