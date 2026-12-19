defmodule Tightbeam.E2E.OnboardStagingTest do
  # A sign-in stages its credential in a temporary folder named by the gateway.
  # Folders another gateway left there, which this one can't write to, must not
  # get in its way. The folders used to be numbered by a counter that starts
  # again with each gateway, so the test takes every number it could reach.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  @numbers 200_000

  @tag stands_in: "local OpenAI-compatible server: e2e/fake_model"
  test "a local-openai sign-in succeeds beside folders it can't write to", context do
    ctx = journey_ctx(context)

    {out, code} =
      System.cmd(
        "python3",
        [
          "-I",
          "-c",
          "import os, sys\nfor n in range(1, int(sys.argv[2]) + 1): os.mkdir(sys.argv[1] + str(n), 0o500)",
          Path.join(ctx.sandbox.tmp, "tightbeam-local_openai-onboard-"),
          Integer.to_string(@numbers)
        ],
        stderr_to_stdout: true
      )

    assert code == 0, "could not create the folders: #{out}"

    {ctx, rows} = walk(ctx, ["J0"])
    endpoint = start_fake_model!(ctx)

    {out, code} =
      System.cmd(
        Path.join(ctx.base_dir, "bin/tightbeam"),
        ["onboard", "local-openai", "--name", "fake", "--endpoint", endpoint] ++
          ["--owner", ctx.client.user_id, "--as-user", ctx.client.user_id],
        cd: ctx.sandbox.dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ],
        stderr_to_stdout: true
      )

    assert code == 0, "onboard local-openai exited #{code}: #{out}"
    assert_rows(ctx, rows)
  end

  # The CLI asks the server for its models before it stores the sign-in.
  defp start_fake_model!(ctx) do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    script = Path.join(ctx.sandbox.dir, "local-openai-script.json")
    File.write!(script, JSON.encode!(%{"models" => ["e2e-echo"], "rules" => []}))

    model =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :stderr_to_stdout,
        args:
          ["-I", Path.expand("fake_model/fake_model.py", __DIR__)] ++
            ["--port", Integer.to_string(port), "--script", script] ++
            ["--log", Path.join(ctx.sandbox.dir, "local-openai-requests.jsonl")]
      ])

    {:os_pid, pid} = Port.info(model, :os_pid)
    on_exit(fn -> System.cmd("kill", [Integer.to_string(pid)], stderr_to_stdout: true) end)

    assert Enum.any?(1..100, fn _ ->
             case :gen_tcp.connect(~c"127.0.0.1", port, [], 500) do
               {:ok, socket} -> :gen_tcp.close(socket) == :ok
               _ -> Process.sleep(200) && false
             end
           end),
           "the fake model did not listen on #{port}"

    "http://127.0.0.1:#{port}/v1"
  end
end
