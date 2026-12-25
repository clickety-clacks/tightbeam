defmodule Tightbeam.E2E.OnboardStagingTest do
  # A sign-in stages its credential in a temporary folder named by the gateway.
  # Folders another gateway left there, which this one can't write to, must not
  # get in its way. The folders used to be numbered by a counter that starts
  # again with each gateway, so the test takes every number it could reach.
  #
  # Before that sign-in succeeds, the same install is handed keys it must
  # refuse, on `onboard local-openai`, `onboard openai` and `onboard anthropic`
  # with `--api-key`. A refused key must never be repeated: not on stdout or
  # stderr, not in the gateway's log or state. Two kinds are piped. One a header
  # can carry, which a provider refuses with a body quoting it, whole, by its
  # middle or by its end. One no header can carry, a multi-line JSON file piped
  # in place of a key, which must be refused before it is sent. Each error says
  # why the key was refused. The keys are made up.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  @numbers 200_000

  @tag stands_in:
         "local OpenAI-compatible server: e2e/fake_model; OpenAI and Anthropic refusing a key: a local server"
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

    refuse_keys_without_repeating_them!(ctx)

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

  # Every provider gets both kinds of key. The refusing server stands in for
  # the provider: OpenAI and Anthropic through the test-only provider base URL
  # setting, local-openai as its endpoint.
  defp refuse_keys_without_repeating_them!(ctx) do
    {refuser, requests} = start_refusing_provider!(ctx)

    attempts =
      for {provider, args} <- [
            {"local-openai",
             ["local-openai", "--name", "refuser", "--endpoint", refuser <> "/v1"] ++
               ["--owner", ctx.client.user_id]},
            {"openai", ["openai"]},
            {"anthropic", ["anthropic"]}
          ],
          kind <- [:header_legal, :multi_line] do
        {provider, kind, args}
      end

    # Every attempt runs before any fails, so one run names every leak.
    {keys, problems} =
      attempts
      |> Enum.map(fn {provider, kind, args} ->
        key = made_up_key(provider, kind)
        sent_before = request_count(requests)
        {out, code} = onboard_with_key(ctx, args, key.input, refuser)
        sent = request_count(requests) - sent_before

        what = "onboard #{provider} --api-key, #{kind} key"

        case problems(kind, key, out, code, sent) do
          [] ->
            {key, []}

          found ->
            {key,
             Enum.map(found, &"#{what}: #{&1}") ++ ["#{what} printed: #{redacted(out, [key])}"]}
        end
      end)
      |> Enum.unzip()

    problems = stored_in_sandbox(ctx, keys) ++ List.flatten(problems)
    assert problems == [], Enum.join(problems, "\n")
  end

  defp problems(kind, key, out, code, sent) do
    ([
       code == 0 && "it accepted the key",
       for(
         {part, text} <- ["whole key": key.key, middle: key.middle, end: key.tail],
         String.contains?(out, text),
         do: "it repeated the #{part}"
       )
     ] ++
       case kind do
         :header_legal ->
           [
             sent != 1 && "it reached the refusing provider #{sent} times, not once",
             not (out =~ "HTTP 401") && "it did not say the provider refused the key",
             not (out =~ "did not accept the piped input as a valid API key") &&
               "it did not say why the key was refused"
           ]

         :multi_line ->
           [
             sent != 0 && "it was sent to the provider, though no header can carry it",
             not (out =~ "invalid API key format") &&
               "it did not say why the input was refused",
             out =~ "could not reach" &&
               "it blamed the provider for the input's format"
           ]
       end)
    |> List.flatten()
    |> Enum.filter(&is_binary/1)
  end

  # A key with a distinct middle and end, so a provider quoting only a part of
  # it is caught. The multi-line one is a JSON auth file holding such a key.
  defp made_up_key(provider, kind) do
    tag = String.replace(provider <> "#{kind}", ["-", "_"], "")
    middle = "E2EMIDDLE#{tag}#{:rand.uniform(1_000_000_000)}"
    tail = "E2ETAIL#{System.unique_integer([:positive])}x"
    key = "sk-e2e-#{middle}-#{tail}"

    input =
      case kind do
        :header_legal -> key <> "\n"
        :multi_line -> "{\n  \"OPENAI_API_KEY\": \"#{key}\",\n  \"tokens\": null\n}\n"
      end

    %{input: input, key: key, middle: middle, tail: tail}
  end

  defp onboard_with_key(ctx, args, input, refuser) do
    # The key reaches the CLI on stdin only, never in an argument or a file.
    System.cmd(
      "sh",
      ["-c", "printf '%s' \"$KEY_INPUT\" | env -u KEY_INPUT \"$@\"", "sh"] ++
        [Path.join(ctx.base_dir, "bin/tightbeam"), "onboard"] ++
        args ++ ["--as-user", ctx.client.user_id, "--api-key"],
      cd: ctx.sandbox.dir,
      env: [
        {"HOME", ctx.sandbox.home},
        {"TMPDIR", ctx.sandbox.tmp},
        {"TIGHTBEAM_BASE_DIR", ctx.base_dir},
        {"TIGHTBEAM_TEST_PROVIDER_BASE_URLS", "openai=#{refuser},anthropic=#{refuser}"},
        {"KEY_INPUT", input}
      ],
      stderr_to_stdout: true
    )
  end

  # The gateway's log and state, and everything else the sandbox holds.
  defp stored_in_sandbox(ctx, keys) do
    for key <- keys,
        text <- [key.middle, key.tail],
        {found, _} =
          System.cmd("grep", ["-rlsF", "--", text, ctx.sandbox.dir], stderr_to_stdout: true),
        found != "",
        do: "a refused key is stored in the sandbox, in:\n#{found}"
  end

  # A failure message must not repeat the key either.
  defp redacted(out, keys) do
    Enum.reduce(keys, out, fn key, out ->
      out
      |> String.replace(key.key, "<KEY>")
      |> String.replace(key.middle, "<KEY-MIDDLE>")
      |> String.replace(key.tail, "<KEY-END>")
    end)
  end

  # Refuses every request with 401, quoting the presented key the ways
  # providers do: whole, JSON-escaped, by its end ("sk-e****TAIL") and by its
  # middle. It counts requests and keeps no key.
  defp start_refusing_provider!(ctx) do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    requests = Path.join(ctx.sandbox.dir, "refusing-provider-requests")
    File.write!(requests, "")

    server = """
    import http.server, json, sys
    COUNT = sys.argv[2]
    class H(http.server.BaseHTTPRequestHandler):
        def _refuse(self):
            with open(COUNT, "a") as f:
                f.write(self.command + " " + self.path.split("?")[0] + "\\n")
            key = self.headers.get("x-api-key") or (self.headers.get("authorization") or "").removeprefix("Bearer ")
            parts = key.split("-")
            body = json.dumps({"error": {
                "message": "Incorrect API key provided: %s****%s. The key %s was refused; key %s is not valid."
                    % (key[:4], parts[-1], json.dumps(key), parts[2] if len(parts) > 2 else key),
                "type": "invalid_request_error", "code": "invalid_api_key"}}).encode()
            self.send_response(401)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        do_GET = do_POST = _refuse
        def log_message(self, *args):
            pass
    http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
    """

    script = Path.join(ctx.sandbox.dir, "refusing-provider.py")
    File.write!(script, server)

    refuser =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :stderr_to_stdout,
        args: ["-I", script, Integer.to_string(port), requests]
      ])

    {:os_pid, pid} = Port.info(refuser, :os_pid)
    on_exit(fn -> System.cmd("kill", [Integer.to_string(pid)], stderr_to_stdout: true) end)
    await_listening!(port, "the refusing provider")
    {"http://127.0.0.1:#{port}", requests}
  end

  defp request_count(requests),
    do: requests |> File.read!() |> String.split("\n", trim: true) |> length()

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
    await_listening!(port, "the fake model")
    "http://127.0.0.1:#{port}/v1"
  end

  defp await_listening!(port, what) do
    assert Enum.any?(1..100, fn _ ->
             case :gen_tcp.connect(~c"127.0.0.1", port, [], 500) do
               {:ok, socket} -> :gen_tcp.close(socket) == :ok
               _ -> Process.sleep(200) && false
             end
           end),
           "#{what} did not listen on #{port}"
  end
end
