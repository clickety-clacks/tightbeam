defmodule Tightbeam.E2E.Accounts do
  @moduledoc """
  Signs a scripted leg's sandbox in on subscription logins with provider
  accounts on: the machine's shared login and one added account,
  `"e2e-account"` and `"e2e-second"` to the scripted model server.

  Tightbeam, the harness CLI and its adapter are real. The CLI's browser sign-in
  is stood in for by a wrapper on `PATH` that writes the login the CLI would.
  Codex's own OpenAI provider is pointed at the scripted server, and that
  wrapper points Claude at it.
  """

  import ExUnit.Assertions

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Case, Scripted}
  alias Tightbeam.Harness

  @shared "e2e-account"
  @second "e2e-second"
  @wait_ms 300_000
  @keychain_login ".e2e-keychain-login"

  @doc "The shared login's account, as the scripted server knows it."
  def shared, do: @shared

  @doc "The added login's account, as the scripted server knows it."
  def second, do: @second

  @doc """
  Starts a sandbox whose machine is signed in on the shared login and
  walks J0, and adds the second
  login. Returns the context and J0's rows. The context gains `:accounts`, from
  the names above to Tightbeam's account IDs.
  """
  def start_on_both(context) do
    ctx = Case.journey_ctx(context, &sign_in_shared!/1)
    {ctx, rows} = Case.walk(ctx, ["J0"], %{"codex_login" => "working"})
    script!(ctx, [])
    add_second!(ctx)

    assert [%{"id" => shared_id, "slot" => "shared"}, %{"id" => second_id}] = accounts(ctx)
    {Map.put(ctx, :accounts, %{@shared => shared_id, @second => second_id}), rows}
  end

  @doc "Signs in on the added login, and returns its login file."
  def add_second!(ctx) do
    onboard!(ctx, @second, ["--account", "new", "--label", "Second"])

    assert [login] =
             ctx.base_dir
             |> Path.join("homes/**/#{login_file(ctx)}")
             |> Path.wildcard(match_dot: true)
             |> Enum.filter(&(File.read!(&1) =~ @second))

    write_config!(ctx, Path.dirname(login))
    login
  end

  @doc "Runs `tightbeam onboard`, with the browser sign-in done on `account`."
  def onboard!(ctx, account, args \\ []) do
    choose_sign_in!(ctx, account)
    out = cli!(ctx, ["onboard", provider(ctx) | args], [{"PATH", sign_in_path(ctx)}])
    File.write!(Path.join(ctx.sandbox.dir, "onboard.txt"), out, [:append])
  end

  @doc "Has the next browser sign-in done on `account`."
  def choose_sign_in!(ctx, account), do: write_login!(ctx, sign_in_login(ctx), account)

  @doc """
  Before the gateway's first start, signs the machine in on the shared
  subscription login. Returns the gateway environment it needs.
  """
  def sign_in_shared!(ctx) do
    script!(ctx, [])
    write_login!(ctx, Path.join(shared_home(ctx), login_file(ctx)), @shared)
    write_config!(ctx, shared_home(ctx))

    File.write!(
      Path.join([shared_home(ctx), ".tightbeam", "credential.json"]),
      JSON.encode!(%{
        "provider" => provider(ctx),
        "kind" => "subscription",
        "onboarded" => true,
        "terminal" => false,
        "last_health" => "onboarded"
      })
    )

    stand_in!(ctx)
  end

  @doc """
  Before the gateway's first start, stands in for the provider where the sandbox
  does not: the CLI's browser sign-in, Codex's login renewal and the recovery
  check. Returns the gateway environment it needs.
  """
  def stand_in!(ctx) do
    write_sign_in!(ctx)
    [{"PATH", sign_in_path(ctx)} | stand_in_harness!(ctx)]
  end

  defp stand_in_harness!(%{leg: %{harness: "codex"}} = ctx) do
    point_recovery_check!(ctx)
    [{"CODEX_REFRESH_TOKEN_URL_OVERRIDE", fake_url(ctx) <> "/oauth/token"}]
  end

  defp stand_in_harness!(_ctx), do: []

  defp adapter(ctx), do: ctx.leg.harness |> String.to_existing_atom() |> Harness.module!()
  defp provider(ctx), do: to_string(adapter(ctx).credential_provider())
  defp login_file(ctx), do: adapter(ctx).credential_file()
  defp shared_home(ctx), do: Path.join([ctx.base_dir, "homes", E2E.machine(), ctx.leg.harness])

  @doc false
  def shared_claude_expiry!(%{leg: %{harness: "claude"}} = ctx, expires_at) do
    login = put_in(login("claude", @shared), ["claudeAiOauth", "expiresAt"], expires_at)
    File.write!(Path.join(shared_home(ctx), login_file(ctx)), JSON.encode!(login))
  end

  @doc false
  def shared_claude_keychain_only!(%{leg: %{harness: "claude"}} = ctx) do
    claude_keychain_only!(Path.join(shared_home(ctx), login_file(ctx)), @shared)
  end

  @doc """
  Leaves a Claude sign-in as macOS may: no login file, which `sign_in_script`
  then stands in for as the Keychain does, by the folder Claude is given.
  """
  def claude_keychain_only!(login, account) do
    File.write!(Path.join(Path.dirname(login), @keychain_login), account)
    File.rm!(login)
  end

  # The sandbox's Codex config names the scripted server on every leg.
  defp fake_url(ctx) do
    config = File.read!(Path.join([ctx.base_dir, "homes", E2E.machine(), "codex/config.toml"]))
    [url] = Regex.run(~r{http://127\.0\.0\.1:\d+}, config)
    url
  end

  @doc """
  Has every account in `used_up` refused as out of usage, and answers the
  others: `ASK-A` gets `DONE-A`, and so on. Claude sends a message it was
  refused again with the next one, so the last letter in a request counts.
  `rules` come before those. `extra` overrides the scripted server defaults
  (see `e2e/fake_model/fake_model.py`).
  """
  def script!(ctx, used_up, rules \\ [], extra \\ %{}) do
    asks =
      for n <- ?Z..?A//-1,
          do: %{
            "id" => "ask#{<<n>>}",
            "when" => %{"text" => "ASK-#{<<n>>}"},
            "reply" => %{"text" => "DONE-#{<<n>>}"}
          }

    Scripted.script!(
      ctx.sandbox.scripted,
      Map.merge(
        %{
          "codex_login" => "working",
          "used_up" => used_up,
          "rules" => rules ++ asks,
          "default" => %{"text" => "OK"}
        },
        extra
      )
    )
  end

  def accounts(ctx) do
    Substrate.query(
      ctx.base_dir,
      "SELECT id, slot, loginState FROM provider_accounts WHERE harness='#{ctx.leg.harness}' " <>
        "ORDER BY slot='shared' DESC"
    )
  end

  def spawn!(ctx, name, args \\ []) do
    out =
      cli!(
        ctx,
        ["spawn", "--display", "E2E #{name}", "--name", "e2e:#{name}"] ++
          ["--harness", ctx.leg.harness, "--key", "e2e-#{name}"] ++ args
      )

    spawned = JSON.decode!(out)
    key = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
    assert is_binary(key), "spawn returned no session: #{out}"
    key
  end

  def cli!(ctx, args, env \\ []) do
    {out, code} =
      System.cmd(
        Path.join(ctx.base_dir, "bin/tightbeam"),
        args ++ ["--as-user", ctx.client.user_id],
        cd: ctx.sandbox.dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir} | env
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    out
  end

  @doc "Posts to Main as the user. An idle client's connection may be gone, so it connects again."
  def post(ctx, letter) do
    {:ok, client} = ctx.client |> SimClient.disconnect() |> SimClient.reconnect()
    {:ok, client, _id} = SimClient.post(client, ctx.main_key, "Please answer ASK-#{letter}")
    %{ctx | client: client}
  end

  def wake(ctx, session, letter),
    do: cli!(ctx, ["wake", "--session", session, "--prompt", "Please answer ASK-#{letter}"])

  def answered!(ctx, session, letter) do
    assert await(fn -> answers(ctx, session, letter) != [] end),
           failure(ctx, "no DONE-#{letter} from #{session}")

    assert [_] = answers(ctx, session, letter)
  end

  def answers(ctx, session, letter) do
    ctx.base_dir
    |> Substrate.messages(session)
    |> Enum.filter(&(&1["role"] == "assistant" and to_string(&1["content"]) =~ "DONE-#{letter}"))
  end

  # The accounts the scripted server answered a question on. Codex may ask it
  # more than once within a turn.
  def answered_by(ctx, letter) do
    for %{"rule" => "ask" <> ^letter, "reply" => "text"} = request <- requests(ctx),
        uniq: true,
        do: request["account"]
  end

  def requests(ctx), do: Scripted.requests(ctx.sandbox.scripted)

  def holds(ctx) do
    ctx.base_dir
    |> Substrate.query(
      "SELECT state FROM harness_health_incidents WHERE failureClass='rate-limit-dead'"
    )
    |> Enum.map(& &1["state"])
  end

  def checks(ctx) do
    Substrate.query(
      ctx.base_dir,
      "SELECT routeJson, outcome, errorExcerpt, startedAt, finishedAt " <>
        "FROM harness_health_recovery_checks ORDER BY startedAt"
    )
  end

  @doc "The conversations Tightbeam has loaded for this agent."
  def conversations(ctx, agent) do
    ctx.base_dir
    |> Substrate.query(
      "SELECT DISTINCT harnessSessionId FROM harness_pointers WHERE sessionKey='#{agent}'"
    )
    |> Enum.map(& &1["harnessSessionId"])
  end

  def failure(ctx, what) do
    requests =
      ctx
      |> requests()
      |> Enum.map(&"#{&1["path"]} #{&1["account"]} #{&1["rule"]} #{&1["reply"]}")
      |> Enum.take(-40)

    log =
      ctx.gateway.log_path
      |> File.stream!()
      |> Enum.reject(&(&1 =~ "database startup call" or &1 == "\n"))
      |> Enum.take(-60)

    "#{what}\nholds: #{inspect(holds(ctx))}\nchecks: #{inspect(checks(ctx), pretty: true)}\n" <>
      "last requests:\n#{Enum.join(requests, "\n")}\ngateway log:\n#{log}"
  end

  def await(check, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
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

  # Codex's built-in OpenAI provider, whose account the adapter reports on.
  # The scripted server reads plain request bodies only.
  defp write_config!(%{leg: %{harness: "codex"}} = ctx, home) do
    fake = fake_url(ctx)

    File.write!(Path.join(home, "config.toml"), """
    model = "#{ctx.leg.model}"
    check_for_update_on_startup = false
    openai_base_url = "#{fake}/v1"
    chatgpt_base_url = "#{fake}/backend-api"

    [analytics]
    enabled = false

    [feedback]
    enabled = false

    [features]
    plugins = false
    apps = false
    enable_request_compression = false
    """)
  end

  defp write_config!(_ctx, _home), do: :ok

  # Placeholder bytes in the shape the CLI writes for a subscription sign-in.
  defp write_login!(ctx, path, account) do
    File.write!(path, JSON.encode!(login(ctx.leg.harness, account)))
    File.chmod!(path, 0o600)
  end

  # The scripted server tells Claude's accounts apart by access token.
  defp login("claude", account) do
    %{
      "claudeAiOauth" => %{
        "accessToken" => account,
        "refreshToken" => account,
        "expiresAt" => 4_102_444_800_000,
        "scopes" => ["user:inference", "user:profile"],
        "subscriptionType" => "max"
      }
    }
  end

  defp login("codex", account) do
    {out, 0} =
      System.cmd("python3", [
        "-c",
        "import sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); " <>
          "import fake_model as f; print(f.id_token(sys.argv[2])); print(f.RENEWED_ACCESS_TOKEN)",
        Path.expand("../fake_model", __DIR__),
        account
      ])

    [id_token, access_token] = String.split(out)

    %{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => id_token,
        "access_token" => access_token,
        "refresh_token" => account,
        "account_id" => account
      },
      "last_refresh" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  # The recovery check tells Codex to ignore its own config file, so it would
  # call OpenAI. It runs the engine the sessions launch, so that engine is the
  # bundled one, pointed at the scripted server for that check.
  defp point_recovery_check!(ctx) do
    fake = fake_url(ctx)
    bin = Path.join(ctx.base_dir, "adapters/node_modules/@openai/codex/bin")
    engine = Path.join(bin, "codex.js")
    real = Path.join(bin, "codex-real.js")

    args =
      Enum.flat_map(
        [
          ~s(openai_base_url="#{fake}/v1"),
          ~s(chatgpt_base_url="#{fake}/backend-api"),
          "features.enable_request_compression=false",
          "analytics.enabled=false"
        ],
        &["-c", &1]
      )

    File.rename!(engine, real)

    File.write!(engine, """
    #!/usr/bin/env node
    if (process.argv.includes("--ignore-user-config")) {
      process.argv.splice(2, 0, ...#{JSON.encode!(args)});
    }
    await import(#{JSON.encode!(real)});
    """)

    File.chmod!(engine, 0o755)
  end

  # A PATH whose harness CLI skips the browser when it signs in: it writes the
  # login `onboard!/3` chose where the CLI does. Anything else runs the real one.
  defp sign_in_path(ctx),
    do: Path.dirname(sign_in_login(ctx)) <> ":" <> System.get_env("PATH", "")

  defp sign_in_login(ctx), do: Path.join([ctx.sandbox.dir, "sign-in", "login.json"])

  defp write_sign_in!(ctx) do
    login = sign_in_login(ctx)
    File.mkdir_p!(Path.dirname(login))
    cli = adapter(ctx).cli_binary()
    real = System.find_executable(cli) || flunk("no #{cli} CLI on PATH")
    path = Path.join(Path.dirname(login), cli)
    File.write!(path, sign_in_script(ctx, login, real))
    File.chmod!(path, 0o755)
  end

  defp sign_in_script(%{leg: %{harness: "codex"}}, login, real) do
    """
    #!/bin/sh
    if [ "$1" = login ]; then
      echo "Enter this one-time code"
      echo "ABCD-12345"
      umask 077
      cat '#{login}' > "$CODEX_HOME/auth.json"
      exit 0
    fi
    exec '#{real}' "$@"
    """
  end

  # The recovery check gives Claude no address, so it would call Anthropic. This
  # gives every Claude the scripted server's, as Tightbeam gives a session's, and
  # keeps it from Anthropic's other endpoints, which would refuse the placeholder
  # login and have Claude drop it.
  defp sign_in_script(%{leg: %{harness: "claude"}} = ctx, login, real) do
    """
    #!/bin/sh
    if [ "$1 $2" = "auth login" ]; then
      echo "If the browser didn't open, visit: https://claude.invalid/sign-in"
      umask 077
      cat '#{login}' > "$CLAUDE_CONFIG_DIR/.credentials.json"
      echo "Login successful."
      exit 0
    fi
    if [ "$1 $2" = "auth status" ]; then
      printf '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","configDirectory":"%s"}\\n' "$CLAUDE_CONFIG_DIR"
      exit 0
    fi
    if [ -f "$CLAUDE_CONFIG_DIR/#{@keychain_login}" ]; then
      export CLAUDE_CODE_OAUTH_TOKEN="$(cat "$CLAUDE_CONFIG_DIR/#{@keychain_login}")"
    fi
    export ANTHROPIC_BASE_URL='#{fake_url(ctx)}'
    export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
    exec '#{real}' "$@"
    """
  end
end
