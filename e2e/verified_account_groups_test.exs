defmodule Tightbeam.E2E.VerifiedAccountGroupsTest do
  # One card per actual provider account, not per machine: an integration reads
  # which registrations are the same account, on any machine and under its
  # default or a named login, and which are not yet known to be.
  #
  # The gateway runs beside a second machine behind its own sshd (the satellite).
  # Every Codex login is signed in through the packaged `tightbeam onboard`, on
  # the machine it belongs to, so provider evidence comes from Tightbeam's own
  # sign-in path. The accounts are the scripted server's: `e2e-account` and
  # `e2e-second`, whose usage reads the same, and logins whose credential names
  # no account, as a provider that exposes no account identity leaves them.
  use Tightbeam.E2E.Case, area: "verified-account-groups", harnesses: ["codex"]

  import Tightbeam.E2E.Accounts,
    only: [
      add_second!: 1,
      choose_sign_in!: 2,
      cli!: 2,
      cli!: 3,
      onboard!: 2,
      script!: 2,
      second: 0,
      shared: 0,
      sign_in_shared!: 1
    ]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Sandbox, Satellite}

  @moduletag timeout: 20 * 60_000
  @moduletag stands_in: "the Codex browser sign-in and OpenAI's account and usage endpoints"

  @groups "/api/accounts/verified-groups"
  @verification "/api/accounts/verification"

  test "an account signed in on several machines and logins reads as one verified group",
       context do
    {ctx, rows, satellite} = start_with_satellite!(context)
    here = E2E.machine()
    user = ctx.client.user_id

    # The machine's default login was found on disk, not signed in through
    # Tightbeam: it is unresolved, with no group, and no count is claimed.
    here_default = account_id!(ctx, here, "shared")
    snapshot = groups!(ctx)
    assert snapshot["groups"] == []
    assert here_default in snapshot["unverifiedRegistrationIds"]
    assert snapshot["membershipComplete"] == false

    # e2e-account: the default login here, signed in again, and a named login on
    # the satellite. e2e-second: a named login here and the satellite's default.
    onboard!(ctx, shared())
    add_second!(ctx)
    here_named = new_account!(ctx, [here_default], here)

    cli!(
      ctx,
      ["assimilate", "satellite", "--name", "satellite", "--base-dir", satellite.base] ++
        ["--harness", "codex"],
      [{"PATH", satellite.bin <> ":" <> System.get_env("PATH")}]
    )

    choose_sign_in!(ctx, second())
    Satellite.cli!(satellite, user, ["onboard", "openai"])
    there_default = account_id!(ctx, "satellite", "shared")

    choose_sign_in!(ctx, shared())
    Satellite.cli!(satellite, user, ["onboard", "openai", "--account", "new", "--label", "Work"])
    there_named = new_account!(ctx, [there_default], "satellite")

    snapshot = groups!(ctx)
    first = group_of!(snapshot, here_default)
    other = group_of!(snapshot, here_named)
    assert first["registrationIds"] == Enum.sort([here_default, there_named])
    assert other["registrationIds"] == Enum.sort([here_named, there_default])
    assert first["evidence"] == ["provider_verified"]
    assert other["evidence"] == ["provider_verified"]
    assert first["id"] != other["id"]
    assert_one_group_each!(snapshot)
    assert_no_identity!(ctx, snapshot)

    # The two accounts read the same usage, and still stay two accounts.
    assert readings!(ctx, here_default) == readings!(ctx, here_named)
    assert groups!(ctx)["groups"] == snapshot["groups"]

    # A login whose credential names no account stays unresolved on either
    # machine, and the snapshot says membership is incomplete.
    choose_unidentified_sign_in!(ctx, "e2e-unlinked")
    before = ids(ctx)

    cli!(ctx, ["onboard", "openai", "--account", "new", "--label", "Unlinked"], [
      {"PATH", sign_in_path(ctx)}
    ])

    here_unlinked = new_account!(ctx, before, here)
    choose_unidentified_sign_in!(ctx, "e2e-unlinked")
    before = ids(ctx)

    Satellite.cli!(satellite, user, [
      "onboard",
      "openai",
      "--account",
      "new",
      "--label",
      "Unlinked"
    ])

    there_unlinked = new_account!(ctx, before, "satellite")
    snapshot = groups!(ctx)
    assert here_unlinked in snapshot["unverifiedRegistrationIds"]
    assert there_unlinked in snapshot["unverifiedRegistrationIds"]
    refute Enum.any?(snapshot["groups"], &(here_unlinked in &1["registrationIds"]))
    refute Enum.any?(snapshot["groups"], &(there_unlinked in &1["registrationIds"]))
    assert snapshot["membershipComplete"] == false
    provider_groups = snapshot["groups"]

    # The integration's own invocation, from a clean working directory under its
    # process name: the CLI read is the same snapshot, and the opt-in watch
    # prints one capacity snapshot line once it is subscribed.
    assert integration_groups!(ctx) == snapshot
    watch = start_watch!(ctx)
    assert %{"results" => _} = next_line!(watch)

    # Only an administrator's own credential may claim a human verification:
    # not another user's, not an agent session's.
    unlinked = [here_unlinked, there_unlinked]
    cli!(ctx, ["add-user", "sam"])
    same = confirmation(ctx, "same_account", unlinked)

    assert {403, _} =
             SimClient.post_json_as(
               ctx.client,
               ctx.client.cli_token,
               @verification <> "?asUser=sam",
               same
             )

    assert {403, _} =
             SimClient.post_json_as(ctx.client, session_token!(ctx), @verification, same)

    assert groups!(ctx)["groups"] == provider_groups

    # The operator confirms the two unidentified logins are one account.
    # A membership-only change, with no usage change, still prints a line, and
    # the membership read after it shows the change.
    first_confirmation = on_line!(watch, fn -> confirm!(ctx, same) end)
    snapshot = integration_groups!(ctx)
    assert snapshot == groups!(ctx)

    assert %{"evidence" => ["operator_verified"], "registrationIds" => members} =
             group_of!(snapshot, here_unlinked)

    assert members == Enum.sort(unlinked)
    refute Enum.any?(unlinked, &(&1 in snapshot["unverifiedRegistrationIds"]))

    # A confirmation names the logins it saw; a stale one changes nothing.
    stale = update_in(same, ["members"], &Enum.map(&1, fn m -> %{m | "signedInAt" => 1} end))
    assert {409, _} = post(ctx, stale)

    # Accounts the provider shows are different are never merged.
    assert {409, _} = post(ctx, confirmation(ctx, "same_account", [here_default, here_named]))
    assert groups!(ctx)["groups"] == snapshot["groups"]

    # Correction: a standalone confirmation replaces the whole earlier one.
    standalone =
      on_line!(watch, fn -> confirm!(ctx, confirmation(ctx, "standalone", [here_unlinked])) end)

    snapshot = integration_groups!(ctx)

    assert %{"evidence" => ["operator_verified"], "registrationIds" => [^here_unlinked]} =
             group_of!(snapshot, here_unlinked)

    assert there_unlinked in snapshot["unverifiedRegistrationIds"]
    assert {409, _} = post(ctx, withdrawal(first_confirmation))

    # Withdrawal: the account goes back to unresolved.
    on_line!(watch, fn -> assert({200, _} = post(ctx, withdrawal(standalone))) end)
    snapshot = integration_groups!(ctx)
    assert Enum.all?(unlinked, &(&1 in snapshot["unverifiedRegistrationIds"]))
    assert snapshot["groups"] == provider_groups

    # Operator evidence joins provider evidence for the same account.
    joined = confirm!(ctx, confirmation(ctx, "same_account", [here_unlinked, here_default]))
    snapshot = groups!(ctx)
    joined_group = group_of!(snapshot, here_default)

    assert joined_group["registrationIds"] ==
             Enum.sort([here_default, there_named, here_unlinked])

    assert joined_group["evidence"] == ["provider_verified", "operator_verified"]
    assert there_unlinked in snapshot["unverifiedRegistrationIds"]
    assert {200, _} = post(ctx, withdrawal(joined))

    # Replacing a login's current sign-in ends what was confirmed about it.
    held = confirmation(ctx, "same_account", unlinked)
    _replaced = confirm!(ctx, held)
    choose_unidentified_sign_in!(ctx, "e2e-unlinked")

    cli!(ctx, ["onboard", "openai", "--account", here_unlinked], [{"PATH", sign_in_path(ctx)}])

    snapshot = groups!(ctx)
    assert Enum.all?(unlinked, &(&1 in snapshot["unverifiedRegistrationIds"]))
    assert snapshot["groups"] == provider_groups
    assert {409, _} = post(ctx, held)

    # Confirm again on the current logins, then read it all back across a
    # gateway restart and a fresh client connection.
    confirm!(ctx, confirmation(ctx, "same_account", unlinked))
    before_restart = groups!(ctx)
    assert_one_group_each!(before_restart)
    assert_no_identity!(ctx, before_restart)

    flush_lines(watch)
    {:ok, sandbox} = Sandbox.restart(ctx.sandbox)
    {:ok, client} = ctx.client |> SimClient.disconnect() |> SimClient.reconnect()
    ctx = %{ctx | sandbox: sandbox, gateway: sandbox.gateway, client: client}
    assert groups!(ctx) == before_restart

    # The watch reconnects by itself and prints a fresh snapshot, and the
    # membership read after it is unchanged.
    assert %{"results" => _} = next_line!(watch)
    assert integration_groups!(ctx) == before_restart
    stop_watch(watch)

    assert_rows(ctx, rows)
  end

  # The scripted network sandbox on Linux has only a loopback of its own, out of
  # the satellite sshd's reach, so this gateway runs beside its scripted model
  # server without it, as the archetype-sandbox satellite test does.
  defp start_with_satellite!(context) do
    ctx =
      journey_ctx(
        context,
        fn ctx ->
          {[{"PATH", path}], env} =
            ctx |> sign_in_shared!() |> Enum.split_with(&match?({"PATH", _}, &1))

          satellite = Satellite.start!(path |> String.split(":") |> hd())
          send(self(), {:satellite, satellite})
          env ++ [{"PATH", satellite.bin <> ":" <> path}]
        end,
        source_opts()
      )

    assert_received {:satellite, satellite}
    {ctx, rows} = walk(ctx, ["J0"])
    script!(ctx, [])
    {ctx, rows, satellite}
  end

  defp source_opts do
    if :os.type() == {:unix, :darwin},
      do: [],
      else: [scripted: %{E2E.config().scripted | netns: false}]
  end

  defp groups!(ctx) do
    assert {200, %{"groups" => _, "unverifiedRegistrationIds" => _} = body} =
             SimClient.get(ctx.client, @groups)

    assert is_boolean(body["membershipComplete"])
    assert body["membershipComplete"] == (body["unverifiedRegistrationIds"] == [])
    body
  end

  defp group_of!(snapshot, id) do
    assert [group] = Enum.filter(snapshot["groups"], &(id in &1["registrationIds"])),
           "#{id} is in no single group: #{inspect(snapshot)}"

    group
  end

  # A registration is in one group or unresolved, never both, never twice.
  defp assert_one_group_each!(snapshot) do
    grouped = Enum.flat_map(snapshot["groups"], & &1["registrationIds"])
    assert grouped == Enum.uniq(grouped)

    assert MapSet.disjoint?(
             MapSet.new(grouped),
             MapSet.new(snapshot["unverifiedRegistrationIds"])
           )
  end

  # Group IDs are opaque: neither an account name nor its identity hash appears.
  defp assert_no_identity!(ctx, snapshot) do
    text = JSON.encode!(snapshot)
    refute text =~ shared()
    refute text =~ second()
    refute text =~ "e2e-unlinked"

    for %{"identityKey" => key} when is_binary(key) <-
          Substrate.query(ctx.base_dir, "SELECT identityKey FROM provider_accounts") do
      refute text =~ key
    end
  end

  defp readings!(ctx, id) do
    assert {200, %{"sample" => %{"windows" => windows}}} =
             SimClient.get(ctx.client, "/api/capacity/#{id}", refresh: "wait")

    assert windows != []
    windows |> Enum.map(&Map.take(&1, ["usedPercent", "windowSeconds"])) |> Enum.sort()
  end

  defp codex_accounts(ctx) do
    assert {200, %{"accounts" => accounts}} = SimClient.get(ctx.client, "/api/accounts")
    Enum.filter(accounts, &(&1["harness"] == "codex"))
  end

  defp ids(ctx), do: Enum.map(codex_accounts(ctx), & &1["id"])

  defp account_id!(ctx, host, slot) do
    assert [%{"id" => id}] =
             Enum.filter(codex_accounts(ctx), &(&1["host"] == host and &1["slot"] == slot))

    id
  end

  defp new_account!(ctx, before, host) do
    assert [%{"id" => id, "loginState" => "signed_in"}] =
             Enum.filter(codex_accounts(ctx), &(&1["host"] == host and &1["id"] not in before))

    id
  end

  defp confirmation(ctx, kind, ids) do
    accounts = Map.new(codex_accounts(ctx), &{&1["id"], &1})

    %{
      "action" => "confirm",
      "confirmation" => kind,
      "members" =>
        Enum.map(ids, fn id ->
          assert %{"loginState" => "signed_in", "signedInAt" => at} = accounts[id]
          %{"registrationId" => id, "signedInAt" => at}
        end)
    }
  end

  @process "e2e-account-readings"
  @line_wait_ms 90_000

  # The integration server's invocation: the packaged CLI, the gateway
  # credential it discovers, its process name, and an empty working directory.
  defp integration_env(ctx) do
    dir = Path.join(ctx.sandbox.dir, "integration-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    {dir,
     [
       {"HOME", ctx.sandbox.home},
       {"TMPDIR", ctx.sandbox.tmp},
       {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
     ]}
  end

  defp integration_groups!(ctx) do
    {dir, env} = integration_env(ctx)

    {out, code} =
      System.cmd(
        Path.join(ctx.base_dir, "bin/tightbeam"),
        ["accounts", "verified-groups", "--json", "--as-process", @process],
        cd: dir,
        env: env
      )

    assert code == 0, "accounts verified-groups exited #{code}: #{out}"
    assert %{"groups" => _, "unverifiedRegistrationIds" => _} = body = JSON.decode!(out)
    body
  end

  defp start_watch!(ctx) do
    {dir, env} = integration_env(ctx)

    port =
      Port.open({:spawn_executable, Path.join(ctx.base_dir, "bin/tightbeam")}, [
        :binary,
        :exit_status,
        {:line, 16_777_216},
        args:
          ["capacity", "watch", "--json", "--include-membership-changes"] ++
            ["--as-process", @process],
        cd: dir,
        env: Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", [Integer.to_string(pid)], stderr_to_stdout: true) end)
    %{port: port, pid: pid}
  end

  # The next complete NDJSON line the watch prints.
  defp next_line!(%{port: port}, partial \\ "") do
    receive do
      {^port, {:data, {:eol, line}}} -> JSON.decode!(partial <> line)
      {^port, {:data, {:noeol, chunk}}} -> next_line!(%{port: port}, partial <> chunk)
      {^port, {:exit_status, code}} -> flunk("capacity watch exited #{code}")
    after
      @line_wait_ms -> flunk("capacity watch printed no line in #{@line_wait_ms} ms")
    end
  end

  defp flush_lines(%{port: port} = watch) do
    receive do
      {^port, {:data, _}} -> flush_lines(watch)
    after
      0 -> :ok
    end
  end

  # Runs `change` and requires the watch to print a line after it.
  defp on_line!(watch, change) do
    flush_lines(watch)
    result = change.()
    assert %{"results" => _} = next_line!(watch)
    result
  end

  defp stop_watch(%{port: port, pid: pid}) do
    System.cmd("kill", [Integer.to_string(pid)], stderr_to_stdout: true)
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp withdrawal(id), do: %{"action" => "withdraw", "attestationId" => id}

  defp post(ctx, body), do: SimClient.post_json(ctx.client, @verification, body)

  defp confirm!(ctx, body) do
    assert {200, %{"attestationId" => id}} = post(ctx, body)
    assert is_binary(id)
    id
  end

  # An agent session's own credential, as its workdir holds it.
  defp session_token!(ctx) do
    [%{"cliToken" => token} | _] =
      Substrate.query(ctx.base_dir, "SELECT cliToken FROM sessions WHERE cliToken IS NOT NULL")

    token
  end

  # The next sign-in leaves a Codex login whose credential names no account.
  defp choose_unidentified_sign_in!(ctx, account) do
    choose_sign_in!(ctx, account)
    path = Path.join([ctx.sandbox.dir, "sign-in", "login.json"])

    login =
      path
      |> File.read!()
      |> JSON.decode!()
      |> update_in(["tokens"], &Map.delete(&1, "account_id"))

    File.write!(path, JSON.encode!(login))
  end

  defp sign_in_path(ctx),
    do: Path.join(ctx.sandbox.dir, "sign-in") <> ":" <> System.get_env("PATH", "")
end
