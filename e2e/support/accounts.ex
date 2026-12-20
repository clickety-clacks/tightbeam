defmodule Tightbeam.E2E.Accounts do
  @moduledoc """
  Signs a Codex leg's sandbox in on ChatGPT logins with provider accounts on:
  the machine's shared login and one added account, `"e2e-account"` and
  `"e2e-second"` to the scripted model server.

  Tightbeam, Codex and its adapter are real. Codex's own OpenAI provider is
  pointed at the scripted server, and `codex login`'s browser step is stood in
  for by a wrapper that writes the login Codex would.
  """

  import ExUnit.Assertions

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Case, Scripted}

  @shared "e2e-account"
  @second "e2e-second"
  @wait_ms 300_000

  @doc "The shared login's account, as the scripted server knows it."
  def shared, do: @shared

  @doc "The added login's account, as the scripted server knows it."
  def second, do: @second

  @doc """
  Starts a sandbox whose machine is signed in on the shared ChatGPT login and
  has provider accounts on from its first start, walks J0, and adds the second
  login. Returns the context and J0's rows. The context gains `:accounts`, from
  the names above to Tightbeam's account IDs.
  """
  def start_on_both(context) do
    ctx = Case.journey_ctx(context, &prepare/1)
    {ctx, rows} = Case.walk(ctx, ["J0"], %{"codex_login" => "working"})
    script!(ctx, [])
    path = {"PATH", sign_in_path(ctx)}
    cli!(ctx, ["onboard", "openai", "--account", "new", "--label", "Second"], [path])

    assert [login] =
             ctx.base_dir
             |> Path.join("homes/**/auth.json")
             |> Path.wildcard(match_dot: true)
             |> List.delete(Path.join(shared_home(ctx), "auth.json"))

    write_config!(ctx, Path.dirname(login), fake_url(ctx))

    assert [%{"id" => shared_id, "slot" => "shared"}, %{"id" => second_id}] = accounts(ctx)
    {Map.put(ctx, :accounts, %{@shared => shared_id, @second => second_id}), rows}
  end

  # What a machine signed in with `codex login` on a ChatGPT account holds.
  defp prepare(ctx) do
    fake = fake_url(ctx)
    script!(ctx, [])
    point_recovery_check!(ctx, fake)
    write_login!(Path.join(shared_home(ctx), "auth.json"), @shared)
    write_config!(ctx, shared_home(ctx), fake)
    write_sign_in!(ctx)

    File.write!(
      Path.join([shared_home(ctx), ".tightbeam", "credential.json"]),
      JSON.encode!(%{
        "provider" => "openai",
        "kind" => "subscription",
        "onboarded" => true,
        "terminal" => false,
        "last_health" => "onboarded"
      })
    )

    [
      {"PATH", sign_in_path(ctx)},
      {"CODEX_REFRESH_TOKEN_URL_OVERRIDE", fake <> "/oauth/token"},
      {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"}
    ]
  end

  defp shared_home(ctx), do: Path.join([ctx.base_dir, "homes", E2E.machine(), "codex"])

  defp fake_url(ctx) do
    config = File.read!(Path.join(shared_home(ctx), "config.toml"))
    [url] = Regex.run(~r{http://127\.0\.0\.1:\d+}, config)
    url
  end

  @doc """
  Has every account in `used_up` refused as out of usage, and answers the
  others: `ASK-A` gets `DONE-A`, and so on. `rules` come before those.
  """
  def script!(ctx, used_up, rules \\ [], extra \\ %{}) do
    asks =
      for n <- ?A..?Z,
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
  defp write_config!(ctx, home, fake) do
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

  # Placeholder bytes in the shape Codex writes for a ChatGPT sign-in.
  defp write_login!(path, account) do
    {out, 0} =
      System.cmd("python3", [
        "-c",
        "import sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); " <>
          "import fake_model as f; print(f.id_token(sys.argv[2])); print(f.RENEWED_ACCESS_TOKEN)",
        Path.expand("../fake_model", __DIR__),
        account
      ])

    [id_token, access_token] = String.split(out)

    File.write!(
      path,
      JSON.encode!(%{
        "auth_mode" => "chatgpt",
        "OPENAI_API_KEY" => nil,
        "tokens" => %{
          "id_token" => id_token,
          "access_token" => access_token,
          "refresh_token" => account,
          "account_id" => account
        },
        "last_refresh" =>
          DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      })
    )

    File.chmod!(path, 0o600)
  end

  # The recovery check tells Codex to ignore its own config file, so it would
  # call OpenAI. It runs the engine the sessions launch, so that engine is the
  # bundled one, pointed at the scripted server for that check.
  defp point_recovery_check!(ctx, fake) do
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

  # A PATH whose `codex login --device-auth` skips the browser: it prints a code
  # and writes the second login where Codex does. Anything else runs the real one.
  defp sign_in_path(ctx),
    do: Path.join(ctx.sandbox.dir, "codex-stand-in") <> ":" <> System.get_env("PATH", "")

  defp write_sign_in!(ctx) do
    dir = Path.join(ctx.sandbox.dir, "codex-stand-in")
    File.mkdir_p!(dir)
    write_login!(Path.join(dir, "login.json"), @second)
    real = System.find_executable("codex") || flunk("no codex CLI on PATH")
    path = Path.join(dir, "codex")

    File.write!(path, """
    #!/bin/sh
    if [ "$1" = login ]; then
      echo "Enter this one-time code"
      echo "ABCD-12345"
      umask 077
      cat '#{dir}/login.json' > "$CODEX_HOME/auth.json"
      exit 0
    fi
    exec '#{real}' "$@"
    """)

    File.chmod!(path, 0o755)
  end
end
