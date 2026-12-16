defmodule Tightbeam.SentinelLinearWatcherTest do
  use ExUnit.Case, async: false

  test "signed webhook receipt, routing and durable recovery" do
    {output, status} =
      System.cmd("python3", [Path.expand("sentinel_linear_watcher_test.py", __DIR__)],
        stderr_to_stdout: true
      )

    assert status == 0, output
  end
end
