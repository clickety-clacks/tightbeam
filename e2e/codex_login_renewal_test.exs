defmodule Tightbeam.E2E.CodexLoginRenewalTest do
  # A Codex subscription login whose access token has aged out stays usable.
  # Only a running Codex renews that token, so on a host where none ran for a
  # while Tightbeam's model-list check is the first to present the old one, and
  # the account route answers 401. Tightbeam asks Codex to renew its own login
  # before it reads that 401 as a rejected login; only a 401 that survives the
  # renewal is one.
  #
  # Everything Tightbeam and Codex do is real: the packaged gateway's catalog
  # check, the adapter's bundled Codex renewing the login in its own home, the
  # readiness verdict and the placement check of `spawn`. Only OpenAI is stood
  # in for: the scripted model server answers the account model list (401 for
  # every token but the renewed one) and the sign-in service's token renewal,
  # which Codex is pointed at with its own `CODEX_REFRESH_TOKEN_URL_OVERRIDE`.
  #
  # The seeded token's own expiry claim is still ahead and its last renewal is
  # recent, so no Codex process in the sandbox renews it on load: the model-list
  # check's 401 is the only thing that can prompt the renewal. The `codex` on
  # PATH only answers `--version`, so it cannot be what renews it.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.LegGateway
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Sandbox, Scripted}

  @stale {"account-models", "stale"}

  @tag stands_in: "OpenAI's account model list and sign-in token renewal"
  test "an aged-out Codex login is renewed and stays ready", context do
    {ctx, rows} = restart_with_aged_out_login(context, "e2e-refresh")

    assert :ok = await_verdict(ctx)

    assert renewal_steps(ctx) == [
             @stale,
             {"oauth-token", "renewed"},
             {"account-models", "renewed"}
           ]

    refute File.read!(ctx.gateway.log_path) =~ "terminal credential failure"

    {out, code} = run_cli(ctx, spawn_args("e2e:after-renewal", ctx.client.user_id))
    File.write!(Path.join(ctx.sandbox.dir, "spawn-after-renewal.txt"), out)
    assert code == 0, "a Codex session after the renewal was refused (exit #{code}): #{out}"
    assert %{} = spawned = JSON.decode!(out)

    assert is_binary(spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])),
           "spawn returned no session: #{out}"

    assert_rows(ctx, rows)
  end

  # The sign-in service refuses this login's renewal, as it does for a login
  # that is gone. The 401 after that attempt is the rejection.
  @tag stands_in: "OpenAI's account model list and sign-in service refusing a renewal"
  test "a Codex login that cannot be renewed is reported as rejected", context do
    {ctx, rows} = restart_with_aged_out_login(context, "e2e-rejected-refresh")

    assert {:error, {:not_ready, _gap}} = await_verdict(ctx)
    assert renewal_steps(ctx) == [@stale, {"oauth-token", "rejected"}, @stale]
    assert File.read!(ctx.gateway.log_path) =~ "terminal credential failure"

    assert_rows(ctx, rows)
  end

  # With proactive renewal on, Tightbeam asks Codex to renew a login whose
  # `auth.json` it last rewrote days ago, before the model-list check presents
  # the old token: the check never sees a 401.
  @tag stands_in: "OpenAI's account model list and sign-in token renewal"
  test "an idle Codex login is renewed before it expires", context do
    {ctx, rows} =
      restart_with_aged_out_login(context, "e2e-refresh",
        renewal: true,
        last_renewed_days_ago: 6
      )

    assert :ok = await_verdict(ctx)

    assert renewal_steps(ctx) == [
             {"oauth-token", "renewed"},
             {"account-models", "renewed"}
           ]

    log = File.read!(ctx.gateway.log_path)
    assert log =~ "sign-in for codex on #{E2E.machine()} renewed before it expired"
    refute log =~ "terminal credential failure"

    assert_rows(ctx, rows)
  end

  # A login Tightbeam recorded as rejected, which Codex can in fact still
  # renew, is ready again once the renewal works, with no new sign-in: the
  # renewal files the same `credential-present` fact a completed sign-in
  # files, and the incident's own recovery reruns the model list.
  @tag stands_in: "OpenAI's account model list and sign-in service, refusing then renewing"
  test "a login marked rejected is ready again once its renewal works", context do
    {ctx, rows} = restart_with_aged_out_login(context, "e2e-rejected-refresh")
    assert {:error, {:not_ready, _gap}} = await_verdict(ctx)
    assert File.read!(ctx.gateway.log_path) =~ "terminal credential failure"
    seen = length(renewal_requests(ctx))

    # The gateway prints its readiness verdict once, at boot, while the mark
    # still stands; that the mark clears is read from the log and from
    # placement accepting a Codex session again.
    ctx = restart_on_login(ctx, "e2e-refresh", renewal: true, last_renewed_days_ago: 6)

    assert await_log(ctx, "codex on #{E2E.machine()} terminal credential failure resolved"),
           "the rejected mark was not cleared:\n" <> File.read!(ctx.gateway.log_path)

    assert renewal_requests(ctx) |> Enum.drop(seen) |> collapse() == [
             {"oauth-token", "renewed"},
             {"account-models", "renewed"}
           ]

    assert File.read!(ctx.gateway.log_path) =~
             "sign-in for codex on #{E2E.machine()} renewed before it expired"

    {out, code} = run_cli(ctx, spawn_args("e2e:after-cleared-mark", ctx.client.user_id))
    File.write!(Path.join(ctx.sandbox.dir, "spawn-after-cleared-mark.txt"), out)
    assert code == 0, "a Codex session after the mark cleared was refused (exit #{code}): #{out}"

    assert_rows(ctx, rows)
  end

  defp await_log(ctx, text, deadline \\ System.monotonic_time(:millisecond) + 180_000) do
    cond do
      File.read!(ctx.gateway.log_path) =~ text ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(500)
        await_log(ctx, text, deadline)
    end
  end

  # Replaces the sandbox's placeholder API key with a subscription login while
  # the gateway is stopped, then starts the gateway on it.
  defp restart_with_aged_out_login(context, refresh_token, opts \\ []) do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    {restart_on_login(ctx, refresh_token, opts), rows}
  end

  # Stops the gateway, seeds `refresh_token`'s login, and starts it again.
  # `last_renewed_days_ago` backdates the login file's modification time, the
  # only thing Tightbeam reads to tell when Codex last renewed it; `renewal`
  # turns proactive renewal on for the new boot.
  defp restart_on_login(ctx, refresh_token, opts) do
    home = Path.join([ctx.base_dir, "homes", E2E.machine(), "codex"])
    log = ctx.gateway.log_path

    [_, fake_port] =
      Regex.run(
        ~r{base_url = "http://127\.0\.0\.1:(\d+)/v1"},
        File.read!(Path.join(home, "config.toml"))
      )

    reseed = fn ->
      login = Path.join(home, "auth.json")
      File.write!(login, JSON.encode!(aged_out_login(refresh_token)))
      File.chmod!(login, 0o600)

      if days = opts[:last_renewed_days_ago],
        do: File.touch!(login, System.os_time(:second) - days * 86_400)

      File.write!(
        Path.join([home, ".tightbeam", "credential.json"]),
        JSON.encode!(%{
          "provider" => "openai",
          "kind" => "subscription",
          "onboarded" => true,
          "terminal" => false,
          "last_health" => "onboarded"
        })
      )

      # The readiness verdict is read from the gateway log, so an earlier
      # boot's verdict must not be there to be read as this one's.
      File.rename!(log, log <> ".boot-#{System.unique_integer([:positive])}")
    end

    path_codex = Path.join([ctx.sandbox.dir, "path-codex", "codex"])
    File.mkdir_p!(Path.dirname(path_codex))
    File.write!(path_codex, ~s(#!/bin/sh\n[ "$1" = --version ] && echo "codex-cli 0.1.0"\n))
    File.chmod!(path_codex, 0o755)

    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, reseed, [
        {"PATH", Path.dirname(path_codex) <> ":" <> System.get_env("PATH")},
        {"CODEX_REFRESH_TOKEN_URL_OVERRIDE", "http://127.0.0.1:#{fake_port}/oauth/token"},
        {"TIGHTBEAM_SIGN_IN_RENEWAL", to_string(Keyword.get(opts, :renewal, false))}
      ])

    %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
  end

  # Placeholder bytes in the shape Codex writes for a ChatGPT sign-in.
  defp aged_out_login(refresh_token) do
    %{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" =>
          unsigned_jwt(%{
            "email" => "e2e@example.invalid",
            "https://api.openai.com/auth" => %{
              "chatgpt_plan_type" => "pro",
              "chatgpt_account_id" => "e2e-account",
              "chatgpt_user_id" => "e2e-user"
            }
          }),
        "access_token" => unsigned_jwt(%{"exp" => 4_102_444_800, "sub" => "e2e-stale"}),
        "refresh_token" => refresh_token,
        "account_id" => "e2e-account"
      },
      "last_refresh" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  defp unsigned_jwt(claims) do
    part = &Base.url_encode64(JSON.encode!(&1), padding: false)
    part.(%{"alg" => "none", "typ" => "JWT"}) <> "." <> part.(claims) <> ".e2e"
  end

  defp await_verdict(ctx) do
    LegGateway.await_runnable(ctx.gateway, "codex", E2E.machine(),
      timeout_ms: 300_000,
      progress: fn _ -> :ok end
    )
  end

  # What the stand-in saw of the login, in order: each model-list read and
  # each renewal, with repeats of the same step collapsed.
  defp renewal_steps(ctx), do: ctx |> renewal_requests() |> collapse()

  defp renewal_requests(ctx) do
    ctx.sandbox.scripted
    |> Scripted.requests()
    |> Enum.filter(&(&1["api"] in ["account-models", "oauth-token"]))
    |> Enum.map(&{&1["api"], &1["rule"]})
  end

  defp collapse(steps), do: Enum.dedup(steps)

  defp spawn_args(name, user) do
    [
      "spawn",
      "--display",
      "Codex after login renewal",
      "--name",
      name,
      "--harness",
      "codex",
      "--key",
      "#{name}-#{System.unique_integer([:positive])}",
      "--as-user",
      user
    ]
  end

  defp run_cli(ctx, args) do
    System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
      cd: ctx.sandbox.dir,
      env: [
        {"HOME", ctx.sandbox.home},
        {"TMPDIR", ctx.sandbox.tmp},
        {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
      ]
    )
  end
end
