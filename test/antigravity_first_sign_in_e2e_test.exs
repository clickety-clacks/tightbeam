defmodule Tightbeam.AntigravityFirstSignInE2ETest do
  use Tightbeam.TestCase, async: false
  @moduletag :tmp_dir

  # A fresh install runs at the ordinary umask, which the stand-in gateway and
  # everything it starts inherit here.
  test "Antigravity signs in on a machine it has never run on, here and on a satellite",
       %{tmp_dir: tmp} do
    runtime =
      Tightbeam.GuardRuntimeFixture.prepare!(tmp, "antigravity_first_sign_in_runtime.exs")

    {output, status} =
      System.cmd(
        "/bin/sh",
        ["-c", ~S(umask 022; exec "$@"), "sh", runtime.executable | runtime.args],
        env: runtime.env,
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "antigravity-first-sign-in: ok"
  end
end
