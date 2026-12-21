defmodule Tightbeam.E2E.AntigravityCapacityServingTest do
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.{Accounts, Sandbox}

  @moduletag timeout: 15 * 60_000
  @host "capacity-satellite"
  @destination "fixture@capacity.invalid"
  @added "acct_e2e_added"

  @tag stands_in: "Antigravity's satellite probe and quota response"
  test "capacity identifies a discovered shared login as serving for new and existing records",
       context do
    ctx = journey_ctx(context, &prepare/1)

    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, fn ->
        write_state!(ctx, """
        INSERT INTO hosts (name, ssh, baseDir)
        VALUES ('#{@host}', '#{@destination}', '/fixture/base')
        """)
      end)

    assert Accounts.await(fn -> shared_account(ctx) != nil end)
    %{"id" => id} = shared_account(ctx)

    assert {200, %{"sample" => %{"observedAt" => observed_at} = fresh}} =
             SimClient.get(ctx.client, "/api/capacity/#{id}", refresh: "wait")

    new_account = shared_account(ctx)

    # Recreate the stored state of an earlier package after it verified
    # discovery. The next boot must expose the same cached sample as serving.
    {:ok, sandbox} =
      Sandbox.restart(sandbox, fn ->
        write_state!(ctx, "DELETE FROM account_serving WHERE host='#{@host}'")
      end)

    existing_account = shared_account(ctx)
    existing = cached_capacity(ctx, id)

    # Simulate a later explicit selection of an added account. Discovering
    # the shared profile again must respect the operator's choice.
    {:ok, _sandbox} =
      Sandbox.restart(sandbox, fn ->
        write_state!(ctx, """
        INSERT INTO provider_accounts
          (id, host, provider, harness, label, kind, slot, loginState, loginReason,
           identityReason, enabled, signedInAt, updatedAt, rowVersion)
        SELECT '#{@added}', host, provider, harness, 'Added', kind, '#{@added}',
               loginState, loginReason, identityReason, enabled, updatedAt, updatedAt, rowVersion
        FROM provider_accounts WHERE id='#{id}';
        DELETE FROM account_serving WHERE host='#{@host}';
        INSERT INTO account_serving (harness, host, accountId, revision, reason, sinceAt)
        VALUES ('antigravity', '#{@host}', '#{@added}', 1, 'operator', 1);
        """)
      end)

    assert {200, %{"serving" => true}} = SimClient.get(ctx.client, "/api/accounts/#{@added}")
    assert %{"id" => ^id, "serving" => false} = shared_account(ctx)
    assert %{"serving" => false} = cached_capacity(ctx, id)

    assert %{"working" => true} = new_account
    assert %{"id" => ^id, "working" => true} = existing_account
    assert %{"windows" => windows} = fresh
    assert %{"windows" => ^windows, "observedAt" => ^observed_at} = existing

    assert [
             %{
               "id" => "gemini-daily",
               "model" => "Gemini",
               "usedPercent" => 25.0,
               "scope" => "model",
               "windowSeconds" => 86_400
             },
             %{
               "id" => "gemini-weekly",
               "model" => "Gemini",
               "usedPercent" => 50.0,
               "scope" => "model",
               "windowSeconds" => 604_800
             }
           ] = Enum.sort_by(windows, & &1["id"])

    assert Enum.map([new_account, fresh, existing_account, existing], & &1["serving"]) ==
             [true, true, true, true]

    assert [%{"accountId" => @added, "reason" => "operator"}] =
             Substrate.query(ctx.base_dir, """
             SELECT accountId, reason FROM account_serving
             WHERE harness='antigravity' AND host='#{@host}'
             """)
  end

  defp shared_account(ctx) do
    assert {200, %{"accounts" => accounts}} = SimClient.get(ctx.client, "/api/accounts")

    Enum.find(
      accounts,
      &match?(%{"harness" => "antigravity", "host" => @host, "slot" => "shared"}, &1)
    )
  end

  defp cached_capacity(ctx, id) do
    assert {200, %{"results" => results}} =
             SimClient.get(ctx.client, "/api/capacity", refresh: "cache")

    assert %{"sample" => %{} = sample} = Enum.find(results, &(&1["accountId"] == id))
    sample
  end

  defp write_state!(ctx, sql) do
    {out, status} =
      System.cmd("sqlite3", [Path.join(ctx.base_dir, "state.db"), sql], stderr_to_stdout: true)

    assert status == 0, out
    :ok
  end

  defp prepare(ctx) do
    bin = Path.join(ctx.sandbox.dir, "fixture-bin")
    File.mkdir_p!(bin)
    ssh = Path.join(bin, "ssh")

    File.write!(ssh, """
    #!/usr/bin/env python3
    import json
    import shlex
    import sys

    args = sys.argv[1:]
    if "#{@destination}" not in args or "exec" not in args or len(args) < 3:
        sys.exit(1)

    action = shlex.split(args[-2])
    if action == ["probe"]:
        print(json.dumps({"version": "1.5.22"}))
    elif action == ["usage"]:
        buckets = [
            {"id": "gemini-daily", "window": "daily", "remaining_fraction": 0.75},
            {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.50},
        ]
        data = {"groups": [{"name": "Gemini", "buckets": buckets}]}
        stdout = json.dumps({"status": "SUCCESS", "command": {"data": data}})
        print(json.dumps({"exit": 0, "output": stdout, "error": ""}))
    else:
        sys.exit(1)
    """)

    File.chmod!(ssh, 0o755)

    [
      {"PATH", "#{bin}:#{System.get_env("PATH")}"},
      {"TIGHTBEAM_ANTIGRAVITY_INTERACTIVE", "true"}
    ]
  end
end
