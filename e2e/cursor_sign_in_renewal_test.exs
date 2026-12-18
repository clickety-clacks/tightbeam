defmodule Tightbeam.E2E.CursorSignInRenewalTest do
  # Sign-in renewal is part of every harness adapter. Cursor signs in with an
  # API key, which does not expire, so its adapter answers that it has nothing
  # to renew. The gateway records that answer and clears nothing.
  #
  # No real Cursor account and no Cursor CLI is used: the key is placeholder
  # bytes, and the adapter is asked before anything would run the CLI. A
  # Cursor turn still needs a test with a real signed-in Cursor
  # (`manual:cursor` in e2e/areas.toml raises that banner).
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E
  alias Tightbeam.E2E.Sandbox

  @placeholder "e2e-placeholder\n"

  @tag stands_in: "Cursor sign-in: a placeholder API key; no Cursor CLI or account is used"
  test "cursor's adapter reports that its sign-in has nothing to renew", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    machine = E2E.machine()
    key = Path.join([ctx.base_dir, "auth", "cursor", "api-key"])

    # The files `tightbeam onboard cursor --api-key` leaves behind.
    bank_key = fn ->
      metadata =
        Path.join([ctx.base_dir, "homes", machine, "cursor", ".tightbeam", "credential.json"])

      for path <- [key, metadata], do: File.mkdir_p!(Path.dirname(path))
      File.chmod!(Path.dirname(key), 0o700)
      File.write!(key, @placeholder)
      File.chmod!(key, 0o600)

      File.write!(
        metadata,
        JSON.encode!(%{
          "provider" => "cursor",
          "kind" => "api_key",
          "onboarded" => true,
          "terminal" => false,
          "last_health" => "onboarded"
        })
      )

      :ok
    end

    # Cursor is off unless an installation elects it, which is an application
    # setting; the VM takes it from its own flags.
    env = [
      {"ERL_ZFLAGS", "-tightbeam enabled_dormant_harnesses [cursor]"},
      {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"}
    ]

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, bank_key, env)
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

    assert await(fn -> account(ctx, machine) != nil end),
           "Cursor's shared account was not registered:\n" <>
             File.read!(ctx.gateway.log_path)

    parent = self()

    reject = fn ->
      sql!(ctx, """
      UPDATE provider_accounts SET loginState='needs_sign_in', loginReason='rejected_by_provider'
      WHERE harness='cursor' AND slot='shared' AND host='#{machine}';
      """)

      send(parent, {:incidents_before, incidents(ctx, machine)})
      File.rename!(ctx.gateway.log_path, ctx.gateway.log_path <> ".before-renewal")
      :ok
    end

    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, reject, [{"TIGHTBEAM_SIGN_IN_RENEWAL", "true"}])

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    assert_received {:incidents_before, incidents_before}

    expected =
      "sign-in renewal for cursor on #{machine}: nothing to renew: " <>
        "Cursor signs in with an API key"

    assert await(fn -> File.read!(ctx.gateway.log_path) =~ expected end),
           "the gateway did not record Cursor's answer:\n" <> File.read!(ctx.gateway.log_path)

    refute File.read!(ctx.gateway.log_path) =~
             "sign-in for cursor on #{machine} renewed before it expired"

    assert File.read!(key) == @placeholder

    assert account(ctx, machine) == ["needs_sign_in", "rejected_by_provider"],
           "the rejected mark changed: #{inspect(account(ctx, machine))}"

    assert incidents(ctx, machine) == incidents_before,
           "credential incidents changed: #{inspect(incidents(ctx, machine))}"

    assert_rows(ctx, rows)
  end

  defp account(ctx, machine) do
    ctx.base_dir
    |> Substrate.query(
      "SELECT loginState, loginReason FROM provider_accounts " <>
        "WHERE harness='cursor' AND slot='shared' AND host='#{machine}' " <>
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
        "WHERE harness='cursor' AND host='#{machine}' ORDER BY id"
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
