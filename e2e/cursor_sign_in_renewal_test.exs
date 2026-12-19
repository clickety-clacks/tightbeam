defmodule Tightbeam.E2E.CursorSignInRenewalTest do
  # Sign-in renewal is part of every harness adapter. Cursor signs in with an
  # API key, which does not expire, so its adapter answers that it has nothing
  # to renew. The gateway records that answer and clears nothing: an open
  # credential incident stays open, with no recovery started. (Cursor uses one
  # key per machine, so it never has a provider account to carry a rejected
  # mark.)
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

    parent = self()

    # The files `tightbeam onboard cursor --api-key` leaves behind, and an open
    # credential incident.
    prepare = fn ->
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

      sql!(ctx, """
      INSERT INTO terminal_credential_incidents
        (id, class, state, host, harness, provider, openedAt, openingWatermark,
         openingObservationId, assertionFactId, statementId, recoveryState)
      VALUES ('tcf_e2e_cursor', 'terminal_credential_failure', 'open', '#{machine}', 'cursor',
        'cursor', 1, 0, 'tcfo_e2e_cursor', 0, 'terminal-credential:tcf_e2e_cursor', 'idle');
      """)

      send(parent, {:incident_before, incident(ctx, machine)})
      :ok
    end

    # Cursor is off unless an installation elects it, which is an application
    # setting; the VM takes it from its own flags.
    env = [
      {"ERL_ZFLAGS", "-tightbeam enabled_dormant_harnesses [cursor]"},
      {"TIGHTBEAM_SIGN_IN_RENEWAL", "true"}
    ]

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, prepare, env)
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    assert_received {:incident_before, [%{"state" => "open"}] = incident_before}

    expected =
      "sign-in renewal for cursor on #{machine}: nothing to renew: " <>
        "Cursor signs in with an API key"

    assert await(fn -> File.read!(ctx.gateway.log_path) =~ expected end),
           "the gateway did not record Cursor's answer:\n" <> File.read!(ctx.gateway.log_path)

    refute File.read!(ctx.gateway.log_path) =~
             "sign-in for cursor on #{machine} renewed before it expired"

    assert File.read!(key) == @placeholder

    assert incident(ctx, machine) == incident_before,
           "the credential incident changed: #{inspect(incident(ctx, machine))}"

    assert_rows(ctx, rows)
  end

  defp incident(ctx, machine) do
    Substrate.query(
      ctx.base_dir,
      "SELECT id, state, recoveryState, claimedFactId, pendingFactId, consumedFactId " <>
        "FROM terminal_credential_incidents WHERE harness='cursor' AND host='#{machine}'"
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
