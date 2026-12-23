ExUnit.start(autorun: false)

# Subscription sign-ins at a real terminal, through the real `tightbeam` CLI and
# gateway API. Stood in for: the vendors' sign-in programs. Claude's prints what
# Claude Code 2.1.353 prints, reads keys in raw mode and ignores Ctrl-C when its
# output is a pipe, as 2.1.353 does. Antigravity's behaves the same way; Codex's
# leaves Ctrl-C to the terminal.
defmodule SignInCancelRuntime do
  import ExUnit.Assertions

  alias Tightbeam.{Credentials, DB, Devices, Gateway, Placement, Rules, Schema}
  alias Tightbeam.Wire.Router

  @claude_url "https://claude.ai/oauth/authorize?code=true&state=fixture"
  @codex_url "https://auth.openai.com/codex/device"

  def run do
    for app <- [:bandit, :inets], do: {:ok, _} = Application.ensure_all_started(app)

    Tightbeam.GuardGatewayFixture.run!(fn %{db: db, config: config, base: base} ->
      Devices.add_user(db, "synthetic-admin", true)
      Rules.load!(Path.join(base, "no-rules"), Map.keys(Gateway.handlers(config)))
      :ok = Schema.ensure_all(db, provider_accounts_enabled: true)
      :ok = Tightbeam.Capacity.Store.ensure_schema(db)
      bin = install_vendor_doubles!(base)
      configure_antigravity!(base, bin)
      claude = Path.join(bin, "claude")
      machine = Placement.local_host_name()

      {:ok, server} =
        Credentials.start_link(
          name: Credentials,
          base_dir: base,
          machine: machine,
          provider_accounts_db: db
        )

      config =
        Map.merge(config, %{
          provider_accounts_enabled: true,
          cli_bin: Path.expand("cli/target/release"),
          sh_out: fn _argv ->
            {JSON.encode!(%{"pinned" => true, "supported" => true, "command" => [claude]}), 0}
          end
        })

      opts =
        Router.init(
          db: db,
          base_dir: base,
          handlers: Gateway.handlers(config),
          cli_token: "synthetic-wire-token",
          provider_accounts_enabled: true
        )

      {:ok, listener} =
        Bandit.start_link(plug: {Router, opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false)

      try do
        {:ok, {_address, port}} = ThousandIsland.listener_info(listener)
        ctx = %{db: db, base: base, bin: bin, machine: machine, port: port}

        for route <- [:added_account, :machine_default] do
          ctrl_c_ends_it!(ctx, "anthropic", "claude", route, {"url", @claude_url})
          ctrl_c_ends_it!(ctx, "openai", "codex", route, {"url", @codex_url})
          ctrl_c_ends_it!(ctx, "antigravity", "antigravity", route, nil)
        end

        # What the operator types still reaches the program, on the line Claude
        # Code 2.1.280 printed its link on as well as on 2.1.353's.
        for style <- ["same-line", "next-line"], do: pasted_code_signs_in!(ctx, style)
      after
        Supervisor.stop(listener)
        GenServer.stop(server)
      end
    end)
  end

  defp ctrl_c_ends_it!(ctx, provider, harness, route, link) do
    label = "cancel #{harness}"
    # The first sign-in starts from nothing signed in; nothing may be after it.
    result =
      at_a_terminal!(ctx, "Paste code here if prompted > ", "\x03", provider, route, label)

    assert result["appeared"], "#{provider} never got to its prompt: #{result["screen"]}"

    assert is_integer(result["exit"]) and result["exit"] != 0,
           "Ctrl-C did not end #{provider} (#{route}): #{result["screen"]}"

    if link, do: assert_delivered!(ctx, result, link)
    assert_program_gone!(ctx)

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM provider_accounts WHERE harness=?1 AND loginState='signed_in'",
               [harness]
             )

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM account_writer_leases")
    refute result["screen"] =~ ~s("status": "onboarded")
  end

  defp pasted_code_signs_in!(ctx, style) do
    File.write!(Path.join(ctx.base, "link-style"), style)

    result =
      at_a_terminal!(
        ctx,
        "Paste code here if prompted > ",
        "synthetic-code\r",
        "anthropic",
        :added_account,
        "pasted #{style}"
      )

    assert result["exit"] == 0, result["screen"]
    assert result["screen"] =~ ~s("status": "onboarded")
    assert_delivered!(ctx, result, {"url", @claude_url})

    assert {:ok, [["signed_in"]]} =
             DB.query(ctx.db, "SELECT loginState FROM provider_accounts WHERE label=?1", [
               "pasted #{style}"
             ])
  end

  # The private file is how the link leaves the terminal for the operator. The
  # person at the terminal sees the vendor's own text, with no JSON in it, and
  # nothing is left in the folder they ran the sign-in from.
  defp assert_delivered!(ctx, %{"screen" => screen}, {field, value}) do
    refute screen =~ "onboardingDelivery"
    assert File.ls!(Path.join(ctx.base, "operator")) == []

    files = Path.wildcard(Path.join(ctx.base, "onboarding/onboard-delivery-*.json"))
    assert files != [], "no link was delivered: #{screen}"

    newest =
      Enum.max_by(
        files,
        &(Regex.run(~r/-(\d+)\.json$/, &1) |> List.last() |> String.to_integer())
      )

    assert newest |> File.read!() |> JSON.decode!() |> get_in(["onboardingDelivery", field]) ==
             value

    assert Bitwise.band(File.stat!(newest).mode, 0o777) == 0o600
  end

  defp assert_program_gone!(ctx) do
    pid = ctx.base |> Path.join("vendor-pid") |> File.read!() |> String.trim()
    {_, status} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert status != 0, "the sign-in program #{pid} is still running"
  end

  defp at_a_terminal!(ctx, awaited, keys, provider, route, label) do
    args =
      case route do
        :added_account -> ["--account", "new", "--label", label]
        :machine_default -> []
      end

    command =
      [Path.expand("cli/target/release/tightbeam"), "onboard", provider] ++
        args ++ ["--as-user", "synthetic-admin"]

    cwd = Path.join(ctx.base, "operator")
    File.mkdir_p!(cwd)

    {output, 0} =
      System.cmd(
        "/usr/bin/python3",
        ["-I", Path.expand("test/support/sign_in_at_a_terminal.py"), awaited, keys | command],
        cd: cwd,
        env: [
          {"PATH", ctx.bin <> ":" <> System.fetch_env!("PATH")},
          {"FIXTURE_STATE", ctx.base},
          {"TIGHTBEAM_BASE_DIR", ctx.base},
          {"TIGHTBEAM_MACHINE", ctx.machine},
          {"TIGHTBEAM_URL", "http://127.0.0.1:#{ctx.port}"},
          {"TIGHTBEAM_TOKEN", "synthetic-wire-token"}
        ]
      )

    JSON.decode!(output)
  end

  defp install_vendor_doubles!(base) do
    bin = Path.join(base, "vendor-bin")
    File.mkdir_p!(bin)

    # One raw-mode sign-in prompt for the programs that read keys themselves.
    # Ctrl-C arrives as a byte, which they ignore because stdout is a pipe.
    prompt = ~S"""
    import os, sys, termios, tty
    stdin = sys.stdin.fileno()
    before = termios.tcgetattr(stdin)
    tty.setraw(stdin)
    sys.stdout.write("Paste code here if prompted > ")
    sys.stdout.flush()
    code = b""
    while not code.endswith(b"\r"):
        key = os.read(stdin, 1)
        if key == b"\x03" and not sys.stdout.isatty():
            continue
        if key in (b"\x03", b""):
            termios.tcsetattr(stdin, termios.TCSANOW, before)
            sys.exit(130)
        code += key
    termios.tcsetattr(stdin, termios.TCSANOW, before)
    sys.exit(0 if code == b"synthetic-code\r" else 1)
    """

    File.write!(Path.join(bin, "prompt.py"), prompt)

    write_executable!(Path.join(bin, "claude"), """
    #!/bin/sh
    case "$*" in
      "auth login --claudeai")
        echo $$ > "$FIXTURE_STATE/vendor-pid"
        printf 'Opening browser to sign in…\\n'
        if [ "$(cat "$FIXTURE_STATE/link-style" 2>/dev/null)" = same-line ]; then
          printf "If the browser didn't open, visit: %s\\n" '#{@claude_url}'
        else
          printf "If the browser didn't open, visit:\\n%s\\n" '#{@claude_url}'
        fi
        /usr/bin/python3 -I "#{bin}/prompt.py" || exit $?
        printf '{"claudeAiOauth":{"accessToken":"synthetic"}}' > "$CLAUDE_CONFIG_DIR/.credentials.json"
        ;;
      "auth status --json")
        test -f "$CLAUDE_CONFIG_DIR/.credentials.json" || exit 1
        printf '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","configDirectory":"%s"}\\n' "$CLAUDE_CONFIG_DIR"
        ;;
      *)
        exit 64
        ;;
    esac
    """)

    write_executable!(Path.join(bin, "codex"), """
    #!/bin/sh
    test "$*" = "login --device-auth" || exit 64
    echo $$ > "$FIXTURE_STATE/vendor-pid"
    printf '1. Open this link in your browser and sign in to your account\\n   %s\\n\\n' '#{@codex_url}'
    printf '2. Enter this one-time code (expires in 15 minutes)\\n   ABCD-EFGHI\\n\\n'
    printf 'Paste code here if prompted > '
    exec sleep 600
    """)

    # The sign-in runs with only HOME set, so the state directory is written in.
    write_executable!(Path.join(bin, "agy"), """
    #!/bin/sh
    test "$*" = "--login --disable-telemetry" || exit 64
    echo $$ > "#{base}/vendor-pid"
    exec /usr/bin/python3 -I "#{bin}/prompt.py"
    """)

    bin
  end

  defp configure_antigravity!(base, bin) do
    native = Path.join(base, "antigravity-native")
    File.mkdir_p!(Path.join([native, ".gemini", "antigravity-cli"]))
    agy = Path.join(bin, "agy")
    Application.put_env(:tightbeam, :antigravity_interactive, true)
    Application.put_env(:tightbeam, :antigravity_cli, agy)
    Application.put_env(:tightbeam, :antigravity_native_home, native)

    {platform, 0} =
      System.cmd("/usr/bin/python3", [
        "-I",
        "-c",
        "import platform; m = platform.machine().lower(); " <>
          "c = {'aarch64': 'arm64', 'arm64': 'arm64', 'amd64': 'x86_64'}.get(m, m); " <>
          "print(platform.system().lower() + '_' + c)"
      ])

    digest = :crypto.hash(:sha256, File.read!(agy)) |> Base.encode16(case: :lower)

    Application.put_env(:tightbeam, :antigravity_cli_pins, %{
      digest => %{"platform" => String.trim(platform), "version" => "stand-in", "args" => []}
    })
  end

  defp write_executable!(path, body) do
    File.write!(path, body)
    File.chmod!(path, 0o755)
  end
end

SignInCancelRuntime.run()
IO.puts("sign-in-cancel: ok")
