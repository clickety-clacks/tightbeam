defmodule Tightbeam.SignInCancelE2ETest do
  use Tightbeam.TestCase, async: false
  @moduletag :tmp_dir

  test "the operator gets the sign-in link, and Ctrl-C ends the sign-in on every harness",
       %{tmp_dir: tmp} do
    Tightbeam.GuardRuntimeFixture.run!(tmp, "sign_in_cancel_runtime.exs", "sign-in-cancel: ok")
  end
end
