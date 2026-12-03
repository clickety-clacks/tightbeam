defmodule Tightbeam.NoticeReceiptRestartTest do
  use Tightbeam.TestCase, async: false

  @tag :tmp_dir
  @tag timeout: 120_000
  test "reopening a committed notice acknowledges its source without a second delivery", %{
    tmp_dir: tmp
  } do
    fixture = Tightbeam.GuardRuntimeFixture.prepare!(tmp, "notice_receipt_restart.exs")

    for phase <- ~w(commit recover) do
      {output, status} =
        System.cmd(fixture.executable, fixture.args ++ [phase],
          env: fixture.env,
          stderr_to_stdout: true
        )

      File.write!(Path.join(tmp, "#{phase}.log"), output)
      assert status == 0, output
      assert output =~ "notice-receipt-restart: #{phase} ok"
    end
  end
end
