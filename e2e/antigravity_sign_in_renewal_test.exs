defmodule Tightbeam.E2E.AntigravitySignInRenewalTest do
  # Sign-in renewal is part of every harness adapter. Antigravity's `agy` has
  # no command that only renews: it refreshes its Google sign-in, and saves it
  # to the file storage Tightbeam forces in the native home, on any
  # authenticated call. So the adapter renews by running `agy usage` once that
  # sign-in file is a day old, and counts the renewal done only when the file
  # moved.
  #
  # What CI does NOT exercise: a real Google token renewal for Antigravity, and
  # the clearing of a rejected mark after one. The sandbox cannot reach Google
  # and holds no real Google sign-in, so here the renewal can only fail. Mark
  # clearing after a renewal is harness-neutral core, covered end to end by
  # the Codex and Claude renewal tests (e2e/codex_login_renewal_test.exs,
  # e2e/claude_sign_in_renewal_test.exs).
  #
  # What this test does exercise, with nothing stood in: the packaged gateway
  # with Antigravity enabled on the real, sha256-pinned `agy` release
  # (downloaded from its pinned URL outside the loopback sandbox and checked
  # against priv/antigravity/releases.json), the model catalog's renewal pass,
  # the adapter's due check on the sign-in file's age, and the real
  # `agy usage` through the target helper. The sign-in file holds placeholder
  # bytes only. `agy` cannot renew it, so the gateway records that the renewal
  # did not renew it, the file is left as it was, and no rejected mark or
  # credential incident is cleared or created.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Antigravity, Sandbox, Scripted}

  @placeholder ~s({"access_token":"e2e-placeholder","refresh_token":"e2e-placeholder",) <>
                 ~s("token_type":"Bearer","expiry":"2000-01-01T00:00:00Z"})

  @tag stands_in:
         "Nothing: the real pinned agy runs and cannot reach Google. CI does not exercise " <>
           "a real Google token renewal for Antigravity, nor clearing a rejected mark after one"
  test "an Antigravity sign-in agy cannot renew is left as it was", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    machine = E2E.machine()

    agy = Antigravity.install!()
    native = Path.expand(Path.join(ctx.sandbox.dir, "antigravity-home"))
    profile = Path.join([native, ".gemini", "antigravity-cli"])
    token = Path.join(profile, "antigravity-oauth-token")

    for dir <- [native, Path.join(native, ".gemini"), profile] do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
    end

    # Antigravity on the pinned agy and a private native profile, with provider
    # accounts on so its shared account is registered.
    env = [
      {"TIGHTBEAM_ANTIGRAVITY_INTERACTIVE", "true"},
      {"TIGHTBEAM_ANTIGRAVITY_CLI", agy},
      {"TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME", native},
      {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"}
    ]

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, fn -> :ok end, env)
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

    assert await(fn -> account(ctx, machine) != nil end),
           "Antigravity's shared account was not registered:\n" <>
             File.read!(ctx.gateway.log_path)

    # While the gateway is stopped: a sign-in file last saved two days ago, and
    # a rejected mark on the account, as a turn records it.
    saved_at = System.os_time(:second) - 2 * 86_400
    parent = self()

    age_and_reject = fn ->
      File.write!(token, @placeholder)
      File.chmod!(token, 0o600)
      File.touch!(token, saved_at)

      sql!(ctx, """
      UPDATE provider_accounts SET loginState='needs_sign_in', loginReason='rejected_by_provider'
      WHERE harness='antigravity' AND slot='shared' AND host='#{machine}';
      """)

      send(parent, {:incidents_before, incidents(ctx, machine)})
      File.rename!(ctx.gateway.log_path, ctx.gateway.log_path <> ".before-renewal")
      :ok
    end

    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, age_and_reject, [{"TIGHTBEAM_SIGN_IN_RENEWAL", "true"}])

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    assert_received {:incidents_before, incidents_before}

    not_renewed = "sign-in renewal for antigravity on #{machine} did not renew it: "

    assert await(fn -> File.read!(ctx.gateway.log_path) =~ not_renewed end),
           "the gateway did not record agy's renewal attempt:\n" <>
             File.read!(ctx.gateway.log_path)

    refute File.read!(ctx.gateway.log_path) =~
             "sign-in for antigravity on #{machine} renewed before it expired"

    # The real agy ran in the sandbox: it creates its installation id in the
    # native profile on first run.
    assert File.regular?(Path.join(profile, "installation_id")),
           "agy never ran in the native profile"

    assert File.stat!(token, time: :posix).mtime == saved_at,
           "the sign-in file moved, but agy cannot have renewed it"

    assert File.read!(token) == @placeholder

    assert account(ctx, machine) == ["needs_sign_in", "rejected_by_provider"],
           "the rejected mark changed: #{inspect(account(ctx, machine))}"

    assert incidents(ctx, machine) == incidents_before,
           "credential incidents changed: #{inspect(incidents(ctx, machine))}"

    # A sign-in made through Tightbeam lives in a login home instead. Only its
    # file is old here; the native profile's was just saved and is not due.
    slot_home = Path.join([ctx.base_dir, "homes", machine, "antigravity"])
    login_home = Path.expand(Path.join([slot_home, ".tightbeam", "login-homes", "e2e-epoch"]))
    login_profile = Path.join([login_home, ".gemini", "antigravity-cli"])
    login_token = Path.join(login_profile, "antigravity-oauth-token")

    commit_login_home = fn ->
      File.touch!(token, System.os_time(:second))

      for dir <- [login_home, Path.join(login_home, ".gemini"), login_profile] do
        File.mkdir_p!(dir)
        File.chmod!(dir, 0o700)
      end

      File.write!(login_token, @placeholder)
      File.chmod!(login_token, 0o600)
      File.touch!(login_token, saved_at)

      sql!(ctx, """
      INSERT INTO account_home_epochs (accountId, epoch, path)
      SELECT id, 'e2e-epoch', '#{login_home}' FROM provider_accounts
      WHERE harness='antigravity' AND slot='shared' AND host='#{machine}';
      """)

      File.rename!(ctx.gateway.log_path, ctx.gateway.log_path <> ".native-profile")
      :ok
    end

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, commit_login_home, [])
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

    assert await(fn -> File.read!(ctx.gateway.log_path) =~ not_renewed end),
           "the gateway did not ask agy to renew the login home's sign-in:\n" <>
             File.read!(ctx.gateway.log_path)

    assert File.regular?(Path.join(login_profile, "installation_id")),
           "agy never ran in the login home"

    assert File.stat!(login_token, time: :posix).mtime == saved_at
    assert File.read!(login_token) == @placeholder

    assert_rows(ctx, rows)
  end

  # A shared login that was not made through Tightbeam stays in the host's
  # native profile, so Tightbeam never makes a sign-in home for it. A launch on
  # it must not need one. `agy` cannot reach Google here, so this shows that the
  # session's process starts, not that a turn is answered.
  #
  # The gateway is started with Antigravity as its default harness, as an
  # installation that uses only Antigravity sets it, and the session is spawned
  # without naming a harness, so it runs on that default.
  @tag stands_in: "Nothing: the real pinned agy is launched and cannot reach Google"
  test "an Antigravity session on the native profile starts with renewal on", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    agy = Antigravity.install!()
    native = Path.expand(Path.join(ctx.sandbox.dir, "antigravity-home"))
    profile = Path.join([native, ".gemini", "antigravity-cli"])

    for dir <- [native, Path.join(native, ".gemini"), profile] do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
    end

    token = Path.join(profile, "antigravity-oauth-token")
    File.write!(token, @placeholder)
    File.chmod!(token, 0o600)

    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, fn -> :ok end, [
        {"TIGHTBEAM_ANTIGRAVITY_INTERACTIVE", "true"},
        {"TIGHTBEAM_ANTIGRAVITY_CLI", agy},
        {"TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME", native},
        {"TIGHTBEAM_SIGN_IN_RENEWAL", "true"},
        {"TIGHTBEAM_DEFAULT_HARNESS", "antigravity"},
        {"TIGHTBEAM_DEFAULT_MODEL", "auto"}
      ])

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

    spawn = ["spawn", "--display", "Antigravity launch", "--name", "e2e:antigravity"]
    out = cli!(ctx, spawn ++ ["--key", "antigravity-launch"])
    spawned = JSON.decode!(out)
    session = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
    assert is_binary(session), "spawn returned no session: #{out}"

    assert [%{"harness" => "antigravity"}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT harness FROM sessions WHERE sessionKey='#{session}'"
             ),
           "a spawn naming no harness did not run on the default, Antigravity"
    cli!(ctx, ["wake", "--session", session, "--prompt", "Please answer"])

    assert await(fn -> launches(ctx) != [] and Enum.all?(launches(ctx), &settled?/1) end),
           "no Antigravity launch settled: #{inspect(launches(ctx))}\n" <>
             File.read!(ctx.gateway.log_path)

    # A launch gets its process id once its launcher may run the harness, and
    # otherwise the error that stopped it.
    for launch <- launches(ctx) do
      assert launch["osPid"], "the launch was refused: #{inspect(launch)}"
    end

    assert_rows(ctx, rows)
  end

  # A person's first Antigravity sign-in on a machine that has none, through to
  # an answer. The packaged command signs in to a login home of its own, and the
  # first session must run there. The native home beside it, which Tightbeam also
  # makes, is not signed in, and a turn would be answered there too (here the
  # model takes a placeholder key), so the test asks which home the session's
  # engine runs in. agy is already where Tightbeam would download it to, because
  # the sandbox cannot reach Google.
  @tag stands_in:
         "Google's sign-in, by an agy whose --login saves a placeholder token; " <>
           "Gemini's API, by the scripted model server"
  test "a first sign-in with onboard antigravity runs a session that answers", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    machine = E2E.machine()
    agy = Path.join([ctx.base_dir, "antigravity", "agy"])
    pinned = Antigravity.stand_in_sign_in!(agy, @placeholder)

    {:ok, sandbox} =
      Sandbox.restart(
        ctx.sandbox,
        fn -> :ok end,
        [{"TIGHTBEAM_ANTIGRAVITY_INTERACTIVE", "true"}] ++ pinned
      )

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    assert account(ctx, machine) == nil, "Antigravity was signed in before the sign-in"

    onboard!(ctx)
    assert account(ctx, machine) == ["signed_in", "ok"]

    assert [%{"path" => home}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT path FROM account_home_epochs WHERE accountId='#{account_id!(ctx, "shared")}'"
             )

    assert File.read!(Path.join([home, ".gemini", "antigravity-cli", "antigravity-oauth-token"])) ==
             @placeholder

    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" => [
        %{
          "id" => "first",
          "when" => %{"text" => "ASK-FIRST"},
          "reply" => %{"text" => "DONE-FIRST"}
        }
      ],
      "default" => %{"text" => "OK"}
    })

    spawn = ["spawn", "--display", "Antigravity first", "--name", "e2e:antigravity-first"]
    model = Antigravity.model(&cli!(ctx, &1))
    agy_args = ["--harness", "antigravity", "--model", model, "--key", "agy-first"]
    spawned = JSON.decode!(cli!(ctx, spawn ++ agy_args))
    session = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
    cli!(ctx, ["wake", "--session", session, "--prompt", "Please answer ASK-FIRST"])

    assert await(fn -> answered(ctx, session, "DONE-FIRST") != [] end),
           "the first session did not answer: #{inspect(turns(ctx, session))}\n" <>
             File.read!(ctx.gateway.log_path)

    assert [{_adapter, pid}] = running(ctx)

    assert Antigravity.launch_home(agy, pid) == home,
           "the session's engine does not run on the sign-in: #{inspect(launches(ctx))}\n" <>
             File.read!(agy <> ".launches")

    assert_rows(ctx, rows)
  end

  # A login Tightbeam finds on the host is an unverified account until a usage
  # read answers, and here none can. It must still serve turns. With provider
  # accounts off at first, the order is the one an upgrade meets: the usage limit
  # stops the login first, provider accounts then register it, and the message
  # waiting on it runs at the reset. With them on from the first start, the hold
  # goes on with accounts on. Either way the gateway restarts during the hold,
  # and the agent carries on after it.
  for first <- ["0", "1"] do
    @first first
    @tag stands_in:
           "Gemini's API, by the scripted model server; a turn here needs no Google sign-in"
    test if(first == "1", do: "with provider accounts on from the start, ", else: "") <>
           "a login found on the host runs its waiting message when its usage limit resets",
         context do
      ctx = journey_ctx(context)
      {ctx, rows} = walk(ctx, ["J0"])
      machine = E2E.machine()

      agy = Antigravity.install!()
      native = Path.expand(Path.join(ctx.sandbox.dir, "antigravity-home"))
      profile = Path.join([native, ".gemini", "antigravity-cli"])

      for dir <- [native, Path.join(native, ".gemini"), profile] do
        File.mkdir_p!(dir)
        File.chmod!(dir, 0o700)
      end

      token = Path.join(profile, "antigravity-oauth-token")
      File.write!(token, @placeholder)
      File.chmod!(token, 0o600)

      answers = fn text -> %{"rules" => [], "default" => %{"text" => text}} end

      Scripted.script!(
        ctx.sandbox.scripted,
        answers.(
          "⚠ Individual quota reached. Please upgrade your subscription to increase your " <>
            "limits. Resets in 2m30s."
        )
      )

      {:ok, sandbox} =
        Sandbox.restart(ctx.sandbox, fn -> :ok end, [
          {"TIGHTBEAM_ANTIGRAVITY_INTERACTIVE", "true"},
          {"TIGHTBEAM_ANTIGRAVITY_CLI", agy},
          {"TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME", native},
          {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", @first}
        ])

      ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
      spawn = ["spawn", "--display", "Antigravity limit", "--name", "e2e:antigravity-limit"]

      agy_args = [
        "--harness",
        "antigravity",
        "--model",
        Antigravity.model(&cli!(ctx, &1)),
        "--key",
        "agy-limit"
      ]

      spawned = JSON.decode!(cli!(ctx, spawn ++ agy_args))
      session = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
      # The provider says the limit resets 2m30s after it is met, which is after
      # this message is sent, so the reset Tightbeam records is no earlier.
      reset_at = System.system_time(:millisecond) + 150_000
      cli!(ctx, ["wake", "--session", session, "--prompt", "Please answer"])

      assert await(fn -> held?(ctx, machine) end),
             "the usage limit did not hold Antigravity: #{inspect(turns(ctx, session))}\n" <>
               File.read!(ctx.gateway.log_path)

      # A message queued behind the hold, before the gateway restarts, gets its
      # own answer; the held one gets the default.
      Scripted.script!(ctx.sandbox.scripted, %{
        "rules" => [
          %{
            "id" => "queued",
            "when" => %{"text" => "QUEUED-DURING-HOLD"},
            "reply" => %{"text" => "ANSWERED-QUEUED"}
          }
        ],
        "default" => %{"text" => "ANSWERED-AFTER-RESET"}
      })

      cli!(ctx, ["wake", "--session", session, "--prompt", "Please answer QUEUED-DURING-HOLD"])

      # It waits behind the hold: delivered to a queued turn, not yet run.
      assert await(fn -> match?([_], asked(ctx, session, "QUEUED-DURING-HOLD")) end)
      assert [queued] = asked(ctx, session, "QUEUED-DURING-HOLD")
      assert held?(ctx, machine)
      assert turn_status(ctx, session, "QUEUED-DURING-HOLD") == ["queued"]
      assert replies(ctx, session, queued) == []

      {:ok, sandbox} =
        Sandbox.restart(ctx.sandbox, fn -> :ok end, [{"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"}])

      ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
      assert await(fn -> account(ctx, machine) == ["unknown", "never_verified"] end)
      assert held?(ctx, machine), "the hold did not survive the restart"

      assert await(fn -> not held?(ctx, machine) end),
             "the hold did not lift at the reset:\n" <> File.read!(ctx.gateway.log_path)

      assert await(fn -> replies(ctx, session, queued) != [] end),
             "the message queued during the hold was not answered: " <>
               "#{inspect(turns(ctx, session))}\n" <> File.read!(ctx.gateway.log_path)

      Process.sleep(10_000)

      assert [reply] = replies(ctx, session, queued),
             "the queued message was answered more than once"

      assert to_string(reply["content"]) =~ "ANSWERED-QUEUED",
             "the queued message got another message's answer: #{inspect(reply)}"

      # The hold lifts, and the queued message runs, no earlier than the reset
      # Tightbeam recorded for the limit.
      assert [%{"dueAt" => due}] = reset_wakes(ctx, session)
      assert due >= reset_at, "the recorded reset is earlier than the provider's"

      assert [%{"resetAt" => ^due, "releasedAt" => released}] = releases(ctx),
             "the hold was not released once, at the recorded reset"

      assert released >= due, "the hold lifted before the reset"

      assert [_ | _] = started = turn_starts(ctx, session, "QUEUED-DURING-HOLD")

      assert Enum.all?(started, &(&1 >= due)),
             "the queued message ran before the reset: #{inspect(started)} < #{due}"

      assert asked(ctx, session, "QUEUED-DURING-HOLD") == [queued]
      assert [_] = answered(ctx, session, "ANSWERED-QUEUED")

      assert await(fn ->
               Enum.any?(
                 messages(ctx, session),
                 &(to_string(&1["content"]) =~ "ANSWERED-AFTER-RESET")
               )
             end),
             "the held message did not run: #{inspect(turns(ctx, session))}\n" <>
               File.read!(ctx.gateway.log_path)

      refute Enum.any?(turns(ctx, session), &(to_string(&1["error"]) =~ "Sign in")),
             "a turn was refused: #{inspect(turns(ctx, session))}"

      assert_rows(ctx, rows)
    end
  end

  # Incident regression (wi_4286991d): an Antigravity usage hold ends when a
  # recovery check reaches the provider and finds room, before the reset the
  # provider gave, as a Codex or Claude hold does. The packaged gateway runs the
  # real pinned agy for both the turns and the check; only Gemini's API is stood
  # in for, by the scripted model server, so this is synthetic verification and
  # not a live canary. The agent holds a Gemini model the pinned agy lists in
  # this sandbox but does not make current in a new conversation. Each check is
  # one headless `agy -p --model <held> --output-format stream-json` run. Its
  # start event's `init.model` must name the held model, and the scripted
  # provider's log must show the request went to it; what agy printed is kept. Each check runs from a private home of its own,
  # removed afterwards, and leaves the login's conversation store as it was.
  # The held model need not be the Neon model of the incident; the exact Neon
  # route is covered from source in test/antigravity_quota_fence_e2e_test.exs.
  # The operator's retry first meets a provider still out and then an unclear
  # answer: the hold and its reset stay. Then the provider answers the check,
  # the hold lifts, the message that waited is answered and a new one runs.
  @tag stands_in:
         "Gemini's API, by the scripted model server; a turn here needs no Google sign-in. " <>
           "agy is the real pinned release, run through a wrapper that records each run"
  test "an Antigravity usage hold lifts before its reset once a recovery check finds the provider has room",
       context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    machine = E2E.machine()

    agy = Path.expand(Path.join([ctx.sandbox.dir, "agy-recorded", "agy"]))
    pinned = Antigravity.recording!(agy)
    package = E2E.config().package
    release = Antigravity.pinned()

    # What this journey tested: the exact package and the pinned agy release.
    IO.puts(
      "e2e antigravity recovery: package #{package.source} (#{package.kind} #{package.ref}, " <>
        "commit #{package.commit}, version #{package.version}, sha256 #{package.sha256}); " <>
        "agy #{release["version"]} #{release["platform"]} sha256 #{release["sha256"]}"
    )
    native = Path.expand(Path.join(ctx.sandbox.dir, "antigravity-recovery-home"))
    profile = Path.join([native, ".gemini", "antigravity-cli"])

    for dir <- [native, Path.join(native, ".gemini"), profile] do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
    end

    token = Path.join(profile, "antigravity-oauth-token")
    File.write!(token, @placeholder)
    File.chmod!(token, 0o600)

    # Test only: the vendor's documented way to point agy's headless mode at a
    # Gemini endpoint with an API key (with the GEMINI_API_KEY and
    # GOOGLE_GEMINI_BASE_URL the gateway passes in a test-provider run). The
    # rest are the settings Tightbeam requires.
    settings = Path.join(profile, "settings.json")

    File.write!(
      settings,
      JSON.encode!(%{
        "agentMode" => "",
        "allowNonWorkspaceAccess" => false,
        "enableTerminalSandbox" => false,
        "toolPermission" => "strict",
        "modelProvider" => "gemini"
      })
    )

    File.chmod!(settings, 0o600)

    quota =
      "⚠ Individual quota reached. Please upgrade your subscription to increase your " <>
        "limits. Resets in 45m0s."

    Scripted.script!(ctx.sandbox.scripted, %{"rules" => [], "default" => %{"text" => quota}})

    {:ok, sandbox} =
      Sandbox.restart(
        ctx.sandbox,
        fn -> :ok end,
        [
          {"TIGHTBEAM_ANTIGRAVITY_INTERACTIVE", "true"},
          {"TIGHTBEAM_ANTIGRAVITY_CLI", agy},
          {"TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME", native},
          {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"}
        ] ++ pinned
      )

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    spawn = ["spawn", "--display", "Antigravity recovery", "--name", "e2e:antigravity-recovery"]
    listed = Antigravity.models(&cli!(ctx, &1))

    # The model list is read from a new agy conversation, so the recording
    # already shows the model agy makes current in one.
    current =
      new_conversation_model(agy) ||
        flunk("agy reported no current model for a new conversation: #{inspect(listed)}")

    model =
      Enum.find(listed, &(&1 != current)) ||
        flunk(
          "fixture blocker: agy lists only #{current}, the model a new conversation already " <>
            "has, so no held model needs selecting: #{inspect(listed)}"
        )

    agy_args = ["--harness", "antigravity", "--model", model, "--key", "agy-recovery"]
    spawned = JSON.decode!(cli!(ctx, spawn ++ agy_args))
    session = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
    # The provider's reset is 45 minutes after the limit is met, which is after
    # this message is sent, so the reset Tightbeam records is no earlier.
    reset_floor = System.system_time(:millisecond) + 45 * 60_000
    cli!(ctx, ["wake", "--session", session, "--prompt", "Please answer HELD-BY-LIMIT"])

    assert await(fn -> held?(ctx, machine) end),
           "the usage limit did not hold Antigravity: #{inspect(turns(ctx, session))}\n" <>
             File.read!(ctx.gateway.log_path)

    assert [%{"dueAt" => reset_at}] = reset_wakes(ctx, session)
    assert reset_at >= reset_floor, "the recorded reset is earlier than the provider's"
    assert [%{"id" => hold}] = usage_holds(ctx, machine)
    # The login the agent's turns ran on: the home of the engine that was asked.
    engine = prompted_launch(agy, "HELD-BY-LIMIT")
    login = engine && Antigravity.launch_home(agy, engine)
    assert is_binary(login), "the engine's home was not recorded"
    profile_sums = Antigravity.launch_profile(agy, engine)

    assert is_binary(profile_sums["antigravity-oauth-token"]),
           "the engine started without its sign-in: #{inspect(profile_sums)}"
    store_before = conversation_store(login)

    cli!(ctx, ["wake", "--session", session, "--prompt", "Please answer QUEUED-DURING-HOLD"])
    assert await(fn -> match?([_], asked(ctx, session, "QUEUED-DURING-HOLD")) end)
    assert [queued] = asked(ctx, session, "QUEUED-DURING-HOLD")
    assert turn_status(ctx, session, "QUEUED-DURING-HOLD") == ["queued"]

    # The provider is still out, then answers unclearly: each retry's check
    # reaches it through agy, and the hold and its reset stay as they were.
    unclear = "I cannot do that right now."

    for {answer, outcome} <- [{quota, "failed"}, {unclear, "inconclusive"}] do
      Scripted.script!(ctx.sandbox.scripted, %{"rules" => [], "default" => %{"text" => answer}})
      checked = length(checks(ctx, hold, outcome))
      launched = check_runs(agy)
      asked = length(Scripted.requests(ctx.sandbox.scripted))
      cli!(ctx, ["harness-health-retry", hold])

      assert await(fn -> length(checks(ctx, hold, outcome)) > checked end),
             "the retry did not record a #{outcome} check: #{inspect(checks(ctx, hold))}\n" <>
               "agy --help as the checks read it: #{inspect(help_runs(agy))}\n" <>
               File.read!(ctx.gateway.log_path)

      assert_checked!(agy, launched, model, login, profile_sums, outcome)

      # The turns are held, so every Gemini request since the retry is a check's,
      # and the provider saw each on the held model.
      assert [_ | _] = requested = gemini_models(ctx, asked)
      assert Enum.all?(requested, &(&1 == model)),
             "a check asked another model: #{inspect(requested)}"

      # The check's conversation stayed in its private home.
      assert conversation_store(login) == store_before

      assert [%{"routeJson" => route} | _] = checks(ctx, hold, outcome)

      assert %{"harness" => "antigravity", "host" => ^machine, "model" => ^model} =
               JSON.decode!(route)

      assert held?(ctx, machine), "a #{outcome} check lifted the hold"
      assert [%{"id" => ^hold}] = usage_holds(ctx, machine)
      assert [%{"dueAt" => ^reset_at}] = reset_wakes(ctx, session)
      assert turn_status(ctx, session, "QUEUED-DURING-HOLD") == ["queued"]
      assert replies(ctx, session, queued) == []
    end

    # The provider has room again: the check gets exactly {"ok":true}.
    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" => [
        %{
          "id" => "recovery-check",
          "when" => %{"text" => "Reply with exactly"},
          "reply" => %{"text" => ~s({"ok":true})}
        },
        %{
          "id" => "queued",
          "when" => %{"text" => "QUEUED-DURING-HOLD"},
          "reply" => %{"text" => "ANSWERED-QUEUED"}
        },
        %{
          "id" => "new",
          "when" => %{"text" => "NEW-AFTER-RECOVERY"},
          "reply" => %{"text" => "ANSWERED-NEW"}
        }
      ],
      "default" => %{"text" => "ANSWERED-AFTER-RECOVERY"}
    })

    launched = check_runs(agy)
    asked = length(Scripted.requests(ctx.sandbox.scripted))
    cli!(ctx, ["harness-health-retry", hold])

    assert await(fn -> not held?(ctx, machine) end),
           "a check that found room did not lift the hold: #{inspect(checks(ctx, hold))}\n" <>
             File.read!(ctx.gateway.log_path)

    assert System.system_time(:millisecond) < reset_at
    assert [_ | _] = checks(ctx, hold, "succeeded")
    assert_checked!(agy, launched, model, login, profile_sums, "succeeded")
    assert model in gemini_models(ctx, asked, "recovery-check"), "no check reached #{model}"

    assert usage_holds(ctx, machine) == []
    refute Enum.any?(reset_wake_states(ctx, session), &(&1 == "fired"))

    assert await(fn -> replies(ctx, session, queued) != [] end),
           "the message queued during the hold was not answered: " <>
             "#{inspect(turns(ctx, session))}\n" <> File.read!(ctx.gateway.log_path)

    assert [reply | _] = replies(ctx, session, queued)
    assert to_string(reply["content"]) =~ "ANSWERED-QUEUED"

    cli!(ctx, ["wake", "--session", session, "--prompt", "Please answer NEW-AFTER-RECOVERY"])

    assert await(fn -> answered(ctx, session, "ANSWERED-NEW") != [] end),
           "a new message after recovery was not answered: #{inspect(turns(ctx, session))}\n" <>
             File.read!(ctx.gateway.log_path)

    # The agent's own turns still run on its login, not on a check's copy.
    assert Antigravity.launch_home(agy, prompted_launch(agy, "NEW-AFTER-RECOVERY")) == login

    refute held?(ctx, machine)
    assert_rows(ctx, rows)
  end

  @check_request ~s(Reply with exactly {"ok":true}.)

  # The model agy made current in the first new conversation it opened.
  defp new_conversation_model(agy) do
    Enum.find_value(Antigravity.acp_messages(agy), fn
      %{direction: "out", message: %{"result" => %{"sessionId" => _} = result}} ->
        current_model(result)

      _ ->
        nil
    end)
  end

  defp current_model(%{"configOptions" => options}) when is_list(options) do
    Enum.find_value(options, fn option ->
      if (option["id"] || option["configId"]) == "model", do: option["currentValue"]
    end)
  end

  defp current_model(_result), do: nil

  # The agy launch that was sent the latest prompt carrying `marker`.
  defp prompted_launch(agy, marker) do
    agy
    |> Antigravity.acp_messages()
    |> Enum.filter(&(&1.direction == "in" and prompt_text(&1.message) =~ marker))
    |> List.last()
    |> case do
      %{pid: pid} -> pid
      nil -> nil
    end
  end

  # The text of a session/prompt request, or "" for any other message.
  defp prompt_text(%{"method" => "session/prompt", "params" => %{"prompt" => prompt}}),
    do: prompt |> List.wrap() |> Enum.map_join("\n", &to_string(&1["text"]))

  defp prompt_text(_message), do: ""

  # The headless agy runs that sent the recovery check's request, by launch.
  defp check_runs(agy) do
    for %{pid: pid, args: ["-p", @check_request | _]} = run <- Antigravity.runs(agy),
        into: %{},
        do: {pid, run}
  end

  # What each `agy --help` a check read printed and how it exited, so a check
  # refused for missing options shows the pinned agy's own listing.
  defp help_runs(agy) do
    for %{args: ["--help"], headless: run} <- Antigravity.runs(agy), do: run
  end

  # Every check run since `before` was one headless request for the held
  # `model` in agy's streaming JSON output, whose one start event names `model`
  # as the model in use, run from a private home of its own (not the
  # held login's) that started with a copy of the login's sign-in and settings
  # (`profile_sums`) and is gone afterwards, after agy listed its options from
  # that home. What agy printed matches the check's `outcome`; it is printed as
  # evidence of the pinned binary's answers.
  defp assert_checked!(agy, before, model, login, profile_sums, outcome) do
    new = Map.drop(check_runs(agy), Map.keys(before))
    assert map_size(new) > 0, "no agy run sent the check request"
    help = for %{args: ["--help"], pid: pid} <- Antigravity.runs(agy), do: pid

    for {pid, run} <- new do
      home = Antigravity.launch_home(agy, pid)
      launched = inspect(File.read(agy <> ".launches"))
      assert is_binary(home) and home != login, "the check ran on the login: #{launched}"

      assert ["antigravity", "home", _digest, "sandboxes" | _] = Enum.reverse(Path.split(home)),
             "the check did not run from a private home: #{launched}"

      refute File.exists?(home |> Path.dirname() |> Path.dirname()),
             "the check's private home was left behind"

      assert Antigravity.launch_profile(agy, pid) == profile_sums,
             "the check's home did not start with the login's sign-in and settings"

      assert Enum.any?(help, &(Antigravity.launch_home(agy, &1) == home)),
             "agy did not list its options from the check's home"

      assert run.args == [
               "-p",
               @check_request,
               "--model",
               model,
               "--output-format",
               "stream-json",
               "--disable-telemetry"
             ]

      %{exit: status, stdout: stdout, stderr: stderr} = run.headless
      events = headless_events(stdout)
      inits = for %{"event" => "init", "init" => %{} = init} <- events, do: init
      results = for %{"event" => "result", "result" => %{} = result} <- events, do: result
      result = List.last(results)

      IO.puts(
        "e2e antigravity recovery check (#{outcome}): agy exit #{status}, " <>
          "init #{inspect(inits)}, result #{inspect(result)}, " <>
          "stderr #{inspect(String.slice(stderr, 0, 400))}"
      )

      # The same run that answered reported the held model in use.
      assert [%{"model" => ^model}] = inits

      case outcome do
        "succeeded" ->
          assert status == 0
          assert [%{"status" => "SUCCESS", "response" => response}] = results
          refute Enum.any?(events, &match?(%{"step_update" => %{"step_type" => "tool"}}, &1))
          assert JSON.decode(String.trim(response)) == {:ok, %{"ok" => true}}

        "failed" ->
          assert String.contains?(stdout <> stderr, "Individual quota reached")

        "inconclusive" ->
          assert status == 0
          assert %{"response" => response} = result
          refute response =~ "Individual quota reached"
          refute JSON.decode(String.trim(response)) == {:ok, %{"ok" => true}}
      end
    end
  end

  # The JSON events agy printed, one per line.
  defp headless_events(stdout) do
    stdout
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case JSON.decode(String.trim(line)) do
        {:ok, %{} = event} -> [event]
        _ -> []
      end
    end)
  end

  # How many entries the two folders agy keeps conversations in hold.
  defp conversation_store(home) do
    for folder <- ["conversations", "brain"], into: %{} do
      case File.ls(Path.join([home, ".gemini", "antigravity-cli", folder])) do
        {:ok, entries} -> {folder, length(entries)}
        {:error, reason} -> {folder, reason}
      end
    end
  end

  # The models of the Gemini requests the scripted provider logged after the
  # first `skip`, optionally only those its rule `rule` answered.
  defp gemini_models(ctx, skip, rule \\ nil) do
    for request <- ctx.sandbox.scripted |> Scripted.requests() |> Enum.drop(skip),
        request["api"] == "gemini",
        is_nil(rule) or request["rule"] == rule,
        do: request["model"]
  end

  defp usage_holds(ctx, machine) do
    Substrate.query(
      ctx.base_dir,
      "SELECT id FROM harness_health_incidents WHERE harness='antigravity' " <>
        "AND host='#{machine}' AND failureClass='rate-limit-dead' AND state='open'"
    )
  end

  defp checks(ctx, hold, outcome \\ nil) do
    ctx.base_dir
    |> Substrate.query(
      "SELECT outcome, routeJson, errorExcerpt FROM harness_health_recovery_checks " <>
        "WHERE holdId='#{hold}' ORDER BY finishedAt DESC"
    )
    |> Enum.filter(&(is_nil(outcome) or &1["outcome"] == outcome))
  end

  defp reset_wake_states(ctx, session) do
    ctx.base_dir
    |> Substrate.query(
      "SELECT state FROM wakes WHERE consumer='rate_limit_reset' AND sessionKey='#{session}'"
    )
    |> Enum.map(& &1["state"])
  end

  defp messages(ctx, session), do: Substrate.messages(ctx.base_dir, session)

  # The agent's messages that ask `marker`.
  defp asked(ctx, session, marker) do
    Enum.filter(
      messages(ctx, session),
      &(&1["role"] == "user" and to_string(&1["content"]) =~ marker)
    )
  end

  # The answers linked to the message they reply to.
  defp replies(ctx, session, %{"id" => id}) do
    Enum.filter(
      messages(ctx, session),
      &(&1["role"] == "assistant" and &1["replyToMessageId"] == id)
    )
  end

  # The wake that lifts the usage hold at the reset the provider gave.
  defp reset_wakes(ctx, session) do
    Substrate.query(
      ctx.base_dir,
      "SELECT dueAt FROM wakes WHERE consumer='rate_limit_reset' AND sessionKey='#{session}'"
    )
  end

  defp releases(ctx) do
    for %{"detail" => detail} <-
          Substrate.query(
            ctx.base_dir,
            "SELECT detail FROM lifecycle_events WHERE kind='rate_limit_hold_released'"
          ),
        do: JSON.decode!(detail)
  end

  defp turn_starts(ctx, session, marker) do
    for turn <-
          Substrate.query(
            ctx.base_dir,
            "SELECT prompt, startedAt FROM turns WHERE sessionKey='#{session}' " <>
              "AND startedAt IS NOT NULL"
          ),
        to_string(turn["prompt"]) =~ marker,
        do: turn["startedAt"]
  end

  defp turn_status(ctx, session, marker) do
    for turn <- Substrate.turns_for_session(ctx.base_dir, session),
        to_string(turn["prompt"]) =~ marker,
        do: turn["status"]
  end

  # The answers carrying `text`, which the scripted model gives one message only.
  defp answered(ctx, session, text) do
    Enum.filter(
      messages(ctx, session),
      &(&1["role"] == "assistant" and to_string(&1["content"]) =~ text)
    )
  end

  # With provider accounts on, an Antigravity agent moved from the host's own
  # login to an account signed in through Tightbeam keeps its conversation and
  # runs on the added account's engine, and no close of the conversation it
  # left fails. The engine it left serves the host's login, so it stays up. A
  # close that succeeds leaves no record here; that the conversation is closed
  # on the account it leaves is asserted on the wire in
  # test/session_account_pin_e2e_test.exs. The added account is signed in with
  # the packaged `tightbeam onboard antigravity`; only Google's part of it is
  # stood in for. The pinned agy runs every turn. No background command is left
  # running across the move: agy keeps the turn that starts a command open until
  # the command ends.
  @tag stands_in:
         "Google's sign-in, by an agy whose --login saves a placeholder token; " <>
           "Gemini's API, by the scripted model server"
  test "with provider accounts on, an Antigravity agent moved between accounts keeps its conversation",
       context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    agy = Path.join(ctx.sandbox.dir, "agy")
    pinned = Antigravity.stand_in_sign_in!(agy, @placeholder)
    native = Path.expand(Path.join(ctx.sandbox.dir, "antigravity-home"))
    profile = Path.join([native, ".gemini", "antigravity-cli"])

    for dir <- [native, Path.join(native, ".gemini"), profile] do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
    end

    File.write!(Path.join(profile, "antigravity-oauth-token"), @placeholder)
    File.chmod!(Path.join(profile, "antigravity-oauth-token"), 0o600)

    ask = fn letter ->
      %{
        "id" => letter,
        "when" => %{"text" => "ASK-#{letter}"},
        "reply" => %{"text" => "DONE-#{letter}"}
      }
    end

    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" => Enum.map(~w(A B C), ask),
      "default" => %{"text" => "OK"}
    })

    {:ok, sandbox} =
      Sandbox.restart(
        ctx.sandbox,
        fn -> :ok end,
        [
          {"TIGHTBEAM_ANTIGRAVITY_INTERACTIVE", "true"},
          {"TIGHTBEAM_ANTIGRAVITY_CLI", agy},
          {"TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME", native},
          {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"}
        ] ++ pinned
      )

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    spawn = ["spawn", "--display", "Antigravity move", "--name", "e2e:antigravity-move"]

    agy_args = [
      "--harness",
      "antigravity",
      "--model",
      Antigravity.model(&cli!(ctx, &1)),
      "--key",
      "agy-move"
    ]

    spawned = JSON.decode!(cli!(ctx, spawn ++ agy_args))
    agent = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])

    answered! = fn letter ->
      cli!(ctx, ["wake", "--session", agent, "--prompt", "Please answer ASK-#{letter}"])
      ask = "ASK-#{letter}"

      assert await(fn ->
               match?([_], asked(ctx, agent, ask)) and
                 replies(ctx, agent, hd(asked(ctx, agent, ask))) != []
             end),
             "#{ask} was not answered: #{inspect(turns(ctx, agent))}\n" <>
               File.read!(ctx.gateway.log_path)

      assert [message] = asked(ctx, agent, ask)
      assert [reply] = replies(ctx, agent, message)
      assert to_string(reply["content"]) =~ "DONE-#{letter}", "#{ask} got #{inspect(reply)}"
    end

    answered!.("A")
    assert [conversation] = conversations(ctx, agent)
    # The host's own login records no residency; an account Tightbeam signed in does.
    assert resident(ctx, agent) in [nil, account_id!(ctx, "shared")]
    old = running(ctx)
    assert old != [], "no Antigravity process ran the agent: #{inspect(launches(ctx))}"

    added = onboard_added!(ctx)
    cli!(ctx, ["tune", "--session", agent, "--account", added])
    answered!.("B")
    assert conversations(ctx, agent) == [conversation], "the agent lost its conversation"
    assert resident(ctx, agent) == added

    # The host's login runs one engine for every agent on it, so it stays up.
    # A close of the conversation there that fails is recorded as
    # runtime_cleanup_unverified, checked below.
    assert Enum.all?(old, &(&1 in running(ctx))),
           "the host login's engine did not stay up for the move: #{inspect(launches(ctx))}"

    assert Enum.any?(running(ctx), fn {key, _pid} -> key =~ added end),
           "no engine runs the added account: #{inspect(launches(ctx))}"

    answered!.("C")
    assert resident(ctx, agent) == added
    assert conversations(ctx, agent) == [conversation]

    assert Substrate.query(
             ctx.base_dir,
             "SELECT detail FROM lifecycle_events WHERE kind='runtime_cleanup_unverified'"
           ) == []

    assert_rows(ctx, rows)
  end

  # Signs in an added Antigravity account with the packaged command. Returns the
  # account's ID.
  defp onboard_added!(ctx) do
    onboard!(ctx, ["--account", "new", "--label", "Second"])

    [%{"id" => id}] =
      Substrate.query(
        ctx.base_dir,
        "SELECT id FROM provider_accounts WHERE harness='antigravity' AND label='Second'"
      )

    id
  end

  # The person pastes the code Google's page gave them into the command.
  defp onboard!(ctx, args \\ []) do
    argv =
      [Path.join(ctx.base_dir, "bin/tightbeam"), "onboard", "antigravity"] ++
        args ++ ["--as-user", ctx.client.user_id]

    {out, code} =
      System.cmd("/bin/sh", ["-c", ~S(echo e2e-code | "$@"), "sh" | argv],
        cd: ctx.sandbox.dir,
        stderr_to_stdout: true,
        env: cli_env(ctx)
      )

    File.write!(Path.join(ctx.sandbox.dir, "onboard.txt"), out, [:append])
    assert code == 0, "onboard antigravity exited #{code}: #{out}"
    assert out =~ ~s("status": "onboarded"), "onboard antigravity: #{out}"
  end

  defp account_id!(ctx, slot) do
    [%{"id" => id}] =
      Substrate.query(
        ctx.base_dir,
        "SELECT id FROM provider_accounts WHERE harness='antigravity' AND slot='#{slot}' " <>
          "AND host='#{E2E.machine()}' AND loginState != 'removed'"
      )

    id
  end

  defp conversations(ctx, agent) do
    ctx.base_dir
    |> Substrate.query(
      "SELECT DISTINCT harnessSessionId FROM harness_pointers WHERE sessionKey='#{agent}'"
    )
    |> Enum.map(& &1["harnessSessionId"])
  end

  # The account the agent's latest conversation was loaded on.
  defp resident(ctx, agent) do
    case Substrate.query(
           ctx.base_dir,
           "SELECT r.accountId FROM harness_pointers p JOIN account_pointer_residency r " <>
             "ON r.pointerId=p.id WHERE p.sessionKey='#{agent}' ORDER BY p.id DESC LIMIT 1"
         ) do
      [%{"accountId" => account}] -> account
      [] -> nil
    end
  end

  defp running(ctx) do
    ctx.base_dir
    |> Substrate.query(
      "SELECT adapterKey, osPid FROM harness_processes WHERE harness='antigravity' " <>
        "AND state='running' AND resolvedAt IS NULL"
    )
    |> Enum.map(&{&1["adapterKey"], &1["osPid"]})
  end

  defp held?(ctx, machine) do
    Substrate.query(
      ctx.base_dir,
      "SELECT adapterKey FROM harness_park_fences WHERE adapterKey='antigravity:shared@#{machine}'"
    ) != []
  end

  defp turns(ctx, session) do
    ctx.base_dir
    |> Substrate.turns_for_session(session)
    |> Enum.map(&Map.take(&1, ["seq", "status", "error"]))
  end

  defp launches(ctx) do
    Substrate.query(
      ctx.base_dir,
      "SELECT adapterKey, state, osPid, lastError FROM harness_processes " <>
        "WHERE harness='antigravity'"
    )
  end

  defp settled?(launch), do: launch["osPid"] != nil or launch["lastError"] != nil

  defp cli!(ctx, args) do
    {out, code} =
      System.cmd(
        Path.join(ctx.base_dir, "bin/tightbeam"),
        args ++ ["--as-user", ctx.client.user_id],
        cd: ctx.sandbox.dir,
        env: cli_env(ctx)
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    out
  end

  defp cli_env(ctx) do
    [
      {"HOME", ctx.sandbox.home},
      {"TMPDIR", ctx.sandbox.tmp},
      {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
    ]
  end

  defp account(ctx, machine) do
    ctx.base_dir
    |> Substrate.query(
      "SELECT loginState, loginReason FROM provider_accounts " <>
        "WHERE harness='antigravity' AND slot='shared' AND host='#{machine}' " <>
        "AND loginState != 'removed'"
    )
    |> case do
      [row] -> [row["loginState"], row["loginReason"]]
      _ -> nil
    end
  end

  defp incidents(ctx, machine) do
    Substrate.query(
      ctx.base_dir,
      "SELECT id, state FROM terminal_credential_incidents " <>
        "WHERE harness='antigravity' AND host='#{machine}' ORDER BY id"
    )
  end

  defp await(check, deadline \\ System.monotonic_time(:millisecond) + 180_000) do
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

  defp sql!(ctx, statements) do
    case System.cmd("sqlite3", [Path.join(ctx.base_dir, "state.db"), statements],
           stderr_to_stdout: true
         ) do
      {_out, 0} -> :ok
      {out, code} -> flunk("sqlite3 exited #{code}: #{out}")
    end
  end
end
