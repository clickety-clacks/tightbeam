defmodule Tightbeam.E2E.ClaudeSignInAgainTest do
  # Signing in again on Claude's shared login ends the rejected mark its provider
  # account carries, as a new sign-in, and the messages held meanwhile run. A
  # Claude subscription and an API key finish on separate paths, so both are used.
  #
  # The mark is written to the account row as a rejection records it. The
  # browser sign-in is stood in for by a wrapper named `claude` that answers
  # `auth login` and `auth status`; every other command goes to the real CLI. The
  # packaged CLI checks an API key with Anthropic before it stages it, and the
  # sandbox cannot reach Anthropic, so the test stages the key itself and makes
  # the CLI's two gateway requests. The gateway then checks the key with the
  # scripted server. Everything else is real.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Sandbox, Scripted}

  @moduletag timeout: 30 * 60_000

  @tag stands_in: "claude.ai's browser sign-in and the CLI's check of an API key with Anthropic"
  test "signing in again clears the rejected mark and runs held messages", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    real = System.find_executable("claude") || flunk("no claude CLI on PATH")
    dir = Path.join(ctx.sandbox.dir, "claude-stand-in")
    wrapper = write_stand_in!(dir, real)

    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" =>
        for(
          n <- ~w(FIRST KEY BROWSER),
          do: %{
            "id" => n,
            "when" => %{"text" => "ASK-#{n}"},
            "reply" => %{"text" => "DONE-#{n}"}
          }
        ),
      "default" => %{"text" => "OK"}
    })

    env = [
      {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"},
      {"PATH", dir <> ":" <> System.get_env("PATH", "")}
    ]

    ctx = restart(ctx, fn -> :ok end, env)

    cli!(
      ctx,
      ["host-env-set", "--host", E2E.machine(), "--harness", "claude"] ++
        ["CLAUDE_CODE_EXECUTABLE=#{wrapper}"]
    )

    ask(ctx, "FIRST")
    assert await(fn -> answer?(ctx, "FIRST") end), failure(ctx, "no first answer")

    ctx = reject_and_hold(ctx, "KEY")
    before = account(ctx)["signedInAt"] || 0
    api_key_sign_in!(ctx)
    assert_released(ctx, "KEY", "api_key", before)

    ctx = reject_and_hold(ctx, "BROWSER")
    before = account(ctx)["signedInAt"]
    cli!(ctx, ["onboard", "anthropic"])
    assert_released(ctx, "BROWSER", "subscription", before)

    assert_rows(ctx, rows)
  end

  defp reject_and_hold(ctx, question) do
    ctx =
      restart(ctx, fn ->
        sql!(ctx, """
        UPDATE provider_accounts SET loginState='needs_sign_in', loginReason='rejected_by_provider'
        WHERE harness='claude' AND slot='shared' AND host='#{E2E.machine()}';
        """)
      end)

    ask(ctx, question)
    Process.sleep(5_000)
    refute answer?(ctx, question)
    assert account(ctx)["loginReason"] == "rejected_by_provider"
    ctx
  end

  defp assert_released(ctx, question, kind, before) do
    assert %{"loginState" => "signed_in", "loginReason" => "ok", "kind" => ^kind} =
             account = account(ctx)

    assert account["signedInAt"] > before
    assert await(fn -> answer?(ctx, question) end), failure(ctx, "#{question} still held")
  end

  defp api_key_sign_in!(ctx) do
    begin = onboard!(ctx, %{phase: "begin"})
    File.write!(Path.join(begin["stagingPath"], ".credentials.json"), "e2e-placeholder-again")

    assert %{"status" => "onboarded"} =
             onboard!(ctx, %{phase: "finish", leaseId: begin["leaseId"]})
  end

  defp onboard!(ctx, params) do
    {:ok, token} = Substrate.cli_token(ctx.base_dir)

    body = %{
      verb: "onboard",
      params: Map.merge(%{provider: "anthropic", kind: "apiKey"}, params),
      asUser: ctx.client.user_id
    }

    {:ok, {{_, status, _}, _headers, response}} =
      :httpc.request(
        :post,
        {~c"http://127.0.0.1:#{ctx.sandbox.port}/agent/dispatch",
         [
           {~c"authorization", ~c"Bearer #{token}"},
           {~c"x-tightbeam-cli-version",
            String.to_charlist(Tightbeam.CliCompatibility.required_version())}
         ], ~c"application/json", JSON.encode!(body)},
        [],
        body_format: :binary
      )

    assert status == 200, "onboard #{params.phase} answered #{status}: #{response}"
    JSON.decode!(response)["result"]
  end

  defp ask(ctx, question),
    do:
      cli!(ctx, ["wake", "--session", ctx.main_key, "--prompt", "Please answer ASK-#{question}"])

  defp answer?(ctx, question) do
    ctx.base_dir
    |> Substrate.messages(ctx.main_key)
    |> Enum.any?(&(&1["role"] == "assistant" and to_string(&1["content"]) =~ "DONE-#{question}"))
  end

  defp account(ctx) do
    [row] =
      Substrate.query(
        ctx.base_dir,
        "SELECT loginState, loginReason, kind, signedInAt FROM provider_accounts " <>
          "WHERE harness='claude' AND slot='shared' AND host='#{E2E.machine()}'"
      )

    row
  end

  defp failure(ctx, what) do
    turns =
      ctx.base_dir
      |> Substrate.turns_for_session(ctx.main_key)
      |> Enum.map(&Map.take(&1, ["seq", "status", "error"]))

    "#{what}: #{inspect(account(ctx))}\nturns: #{inspect(turns)}\n" <>
      File.read!(ctx.gateway.log_path)
  end

  defp restart(ctx, while_stopped, env \\ []) do
    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, while_stopped, env)
    %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
  end

  defp await(check, deadline \\ System.monotonic_time(:millisecond) + 300_000) do
    cond do
      check.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(1_000)
        await(check, deadline)
    end
  end

  # Placeholder login bytes only.
  defp write_stand_in!(dir, real) do
    File.mkdir_p!(dir)
    path = Path.join(dir, "claude")

    File.write!(path, """
    #!/bin/sh
    if [ "$1" = auth ] && [ "$2" = login ]; then
      umask 077
      mkdir -p "$CLAUDE_CONFIG_DIR"
      printf '{"claudeAiOauth":{"accessToken":"e2e-placeholder","refreshToken":"e2e-placeholder","expiresAt":%s000,"scopes":["user:inference"],"subscriptionType":"max"}}' \\
        "$(($(date +%s) + 28800))" > "$CLAUDE_CONFIG_DIR/.credentials.json"
      echo "Login successful."
      exit 0
    fi
    if [ "$1" = auth ] && [ "$2" = status ]; then
      printf '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","configDirectory":"%s"}\\n' "$CLAUDE_CONFIG_DIR"
      exit 0
    fi
    exec '#{real}' "$@"
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp sql!(ctx, statements) do
    case System.cmd("sqlite3", [Path.join(ctx.base_dir, "state.db"), statements],
           stderr_to_stdout: true
         ) do
      {_out, 0} -> :ok
      {out, code} -> flunk("sqlite3 exited #{code}: #{out}")
    end
  end

  defp cli!(ctx, args) do
    {out, code} =
      System.cmd(
        Path.join(ctx.base_dir, "bin/tightbeam"),
        args ++ ["--as-user", ctx.client.user_id],
        cd: ctx.sandbox.dir,
        stderr_to_stdout: true,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    out
  end
end
