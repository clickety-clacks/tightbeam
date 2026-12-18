defmodule Tightbeam.FileHandleWatchTest do
  use Tightbeam.TestCase, async: false
  @moduletag tmp_dir: true

  @soft_limit 256

  @tag timeout: 180_000
  test "a gateway under a low open-file limit warns once its handles pass 80%", %{tmp_dir: tmp} do
    fixture = Tightbeam.GuardRuntimeFixture.prepare!(tmp, "file_handle_watch_runtime.exs")

    # Lower only this gateway's soft limit, then run it as usual.
    {output, status} =
      System.cmd(
        "/bin/sh",
        ["-c", ~s(ulimit -Sn #{@soft_limit} && exec "$0" "$@"), fixture.executable] ++
          fixture.args,
        env: [{"FILE_HANDLE_SOFT_LIMIT", "#{@soft_limit}"} | fixture.env],
        stderr_to_stdout: true
      )

    File.write!(Path.join(tmp, "runtime.log"), output)
    assert status == 0, output
    assert output =~ "file-handle-watch: ok"
  end
end
