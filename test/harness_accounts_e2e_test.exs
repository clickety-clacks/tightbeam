defmodule Tightbeam.HarnessAccountsE2ETest do
  use Tightbeam.TestCase, async: false
  @moduletag :tmp_dir

  test "every harness signs in, serves and manages a second account", %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "harness_accounts_runtime.exs",
      "harness-accounts: ok"
    )
  end
end
