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
  alias Tightbeam.E2E.{Sandbox, Scripted}

  @placeholder ~s({"access_token":"e2e-placeholder","refresh_token":"e2e-placeholder",) <>
                 ~s("token_type":"Bearer","expiry":"2000-01-01T00:00:00Z"})

  @tag stands_in:
         "Nothing: the real pinned agy runs and cannot reach Google. CI does not exercise " <>
           "a real Google token renewal for Antigravity, nor clearing a rejected mark after one"
  test "an Antigravity sign-in agy cannot renew is left as it was", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    machine = E2E.machine()

    agy = install_agy!()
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
  @tag stands_in: "Nothing: the real pinned agy is launched and cannot reach Google"
  test "an Antigravity session on the native profile starts with renewal on", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    agy = install_agy!()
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
        {"TIGHTBEAM_SIGN_IN_RENEWAL", "true"}
      ])

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

    spawn = ["spawn", "--display", "Antigravity launch", "--name", "e2e:antigravity"]
    out = cli!(ctx, spawn ++ ["--harness", "antigravity", "--key", "antigravity-launch"])
    spawned = JSON.decode!(out)
    session = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
    assert is_binary(session), "spawn returned no session: #{out}"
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

      agy = install_agy!()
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
      agy_args = ["--harness", "antigravity", "--model", gemini_model(ctx), "--key", "agy-limit"]
      spawned = JSON.decode!(cli!(ctx, spawn ++ agy_args))
      session = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
      cli!(ctx, ["wake", "--session", session, "--prompt", "Please answer"])

      assert await(fn -> held?(ctx, machine) end),
             "the usage limit did not hold Antigravity: #{inspect(turns(ctx, session))}\n" <>
               File.read!(ctx.gateway.log_path)

      Scripted.script!(ctx.sandbox.scripted, answers.("ANSWERED-AFTER-RESET"))

      {:ok, sandbox} =
        Sandbox.restart(ctx.sandbox, fn -> :ok end, [{"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"}])

      ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
      assert await(fn -> account(ctx, machine) == ["unknown", "never_verified"] end)
      cli!(ctx, ["wake", "--session", session, "--prompt", "Please answer after the reset"])
      assert held?(ctx, machine)

      assert await(fn -> not held?(ctx, machine) end),
             "the hold did not lift at the reset:\n" <> File.read!(ctx.gateway.log_path)

      assert await(fn ->
               ctx.base_dir
               |> Substrate.messages(session)
               |> Enum.any?(&(to_string(&1["content"]) =~ "ANSWERED-AFTER-RESET"))
             end),
             "the waiting message did not run: #{inspect(turns(ctx, session))}\n" <>
               File.read!(ctx.gateway.log_path)

      refute Enum.any?(turns(ctx, session), &(to_string(&1["error"]) =~ "Sign in")),
             "a turn was refused: #{inspect(turns(ctx, session))}"

      assert_rows(ctx, rows)
    end
  end

  # A Gemini model the pinned agy lists itself.
  defp gemini_model(ctx) do
    find = fn ->
      ctx
      |> cli!(["list"])
      |> JSON.decode!()
      |> get_in(["models", E2E.machine(), "antigravity"])
      |> List.wrap()
      |> Enum.find_value(&(String.starts_with?(to_string(&1["model"]), "gemini-") && &1["model"]))
    end

    assert await(fn -> find.() != nil end), "agy listed no Gemini model: #{cli!(ctx, ["list"])}"
    find.()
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
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    out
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

  # The pinned agy release for this platform, fetched once per run from its
  # pinned URL (outside the sandbox) and checked against the archive's sha512
  # and the executable's sha256 in priv/antigravity/releases.json, as the
  # gateway's own provisioning does.
  defp install_agy! do
    repo = Path.expand("..", __DIR__)

    releases =
      repo |> Path.join("priv/antigravity/releases.json") |> File.read!() |> JSON.decode!()

    platform = platform()

    release =
      Enum.find(releases, &(&1["platform"] == platform and Map.has_key?(&1, "url"))) ||
        flunk("no pinned agy release with a download for #{platform}")

    dir = Path.join([E2E.config().run_root, "antigravity-cli", release["version"]])
    agy = Path.join(dir, "agy")

    :global.trans({__MODULE__, :install_agy}, fn ->
      unless File.regular?(agy) and digest(agy, :sha256) == release["sha256"] do
        File.mkdir_p!(dir)
        archive = Path.join(dir, "release.tar.gz")
        curl = System.find_executable("curl") || flunk("no curl on PATH")

        {out, code} =
          System.cmd(curl, ["-fsSL", "--max-time", "600", "-o", archive, release["url"]],
            stderr_to_stdout: true
          )

        assert code == 0, "downloading agy failed (exit #{code}): #{out}"
        assert digest(archive, :sha512) == release["sha512"], "agy archive checksum mismatch"

        extracted = Path.join(dir, "antigravity")
        File.rm(extracted)

        :ok =
          :erl_tar.extract(String.to_charlist(archive), [
            :compressed,
            {:cwd, String.to_charlist(dir)},
            {:files, [~c"antigravity"]}
          ])

        assert digest(extracted, :sha256) == release["sha256"], "agy executable checksum mismatch"
        File.chmod!(extracted, 0o700)
        File.rename!(extracted, agy)
        File.rm!(archive)
      end
    end)

    agy
  end

  defp platform do
    cpu = :erlang.system_info(:system_architecture) |> to_string() |> String.split("-") |> hd()

    case {:os.type(), cpu} do
      {{:unix, :linux}, cpu} when cpu in ["x86_64", "amd64"] -> "linux_x86_64"
      {{:unix, :linux}, cpu} when cpu in ["aarch64", "arm64"] -> "linux_arm64"
      {{:unix, :darwin}, cpu} when cpu in ["aarch64", "arm64"] -> "darwin_arm64"
      other -> flunk("no pinned agy for #{inspect(other)}")
    end
  end

  defp digest(path, algorithm) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(algorithm), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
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
