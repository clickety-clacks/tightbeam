defmodule Tightbeam.Capacity.ClaudeRenewalTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    AccountWriter,
    Credentials,
    DB,
    HarnessProcess,
    Homes,
    Placement,
    ProviderAccounts,
    Schema
  }

  alias Tightbeam.Capacity.{Collector, Refresh, Service, Store}

  @cli Path.expand("../../../cli/target/release/tightbeam", __DIR__)
  @moduletag :tmp_dir

  setup %{tmp_dir: base_dir} do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})
    :ok = Schema.ensure_all(db)
    :ok = ProviderAccounts.ensure_schema(db)
    :ok = ProviderAccounts.ensure_home_schema(db)
    :ok = Store.ensure_schema(db)
    :ok = AccountWriter.ensure_schema(db)

    host = Placement.local_host_name()
    now = System.system_time(:millisecond)

    {:ok, :ok} =
      ProviderAccounts.record_existing_shared(
        db,
        host,
        "anthropic",
        "claude",
        "subscription",
        "signed_in",
        "ok",
        now
      )

    slot_home = Homes.home_path(base_dir, host, :claude, "shared")
    home = Homes.claude_epoch_home(slot_home, "fixture-epoch")

    {:ok, :ok} =
      ProviderAccounts.publish_claude_home(
        db,
        host,
        "shared",
        %{epoch: "fixture-epoch", path: home},
        nil
      )

    id = ProviderAccounts.shared_id(db, "claude", host)
    account = ProviderAccounts.get(db, id)
    sample = %{observed_at: now, plan: "pro", windows: [], diagnostics: [], subscription: %{}}
    assert {:ok, _, _} = Collector.record(db, account, {:ok, sample}, now, now)

    %{db: db, base_dir: base_dir, host: host, id: id, home: home, slot_home: slot_home}
  end

  test "an expired read retains usage and renews once in the committed home", ctx do
    server = start_service(ctx)
    id = ctx.id

    assert %{status: "stale", sample: %{plan: "pro"}, error: %{code: "CREDENTIAL_EXPIRED"}} =
             Refresh.read(server, id, :wait)

    assert_receive {:read_only, path}
    assert path =~ Path.join(ctx.home, ".credentials.json")
    assert_receive {:renewal, ^id, home, lock}
    assert home == ctx.home
    assert lock == Homes.account_writer_lock(ctx.slot_home)
    refute_receive {:read_only, _}
    refute_receive {:renewal, _, _, _}
  end

  test "an existing account writer prevents native renewal", ctx do
    assert {:ok, {:ok, _}} = AccountWriter.reserve(ctx.db, "claude:shared@#{ctx.host}")
    server = start_service(ctx)

    assert %{status: "stale", sample: %{plan: "pro"}, error: %{code: "CREDENTIAL_EXPIRED"}} =
             Refresh.read(server, ctx.id, :wait)

    assert_receive {:read_only, _}
    refute_receive {:renewal, _, _, _}
  end

  test "an expired read logs only fixed renewal diagnostics and retains usage", ctx do
    output = "Claude renewal: supervision failed\nClaude renewal: private-writer-output\n"
    server = start_service(ctx, fn -> :ok end, {output, 1})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{status: "stale", sample: %{plan: "pro"}, error: %{code: "CREDENTIAL_EXPIRED"}} =
                 Refresh.read(server, ctx.id, :wait)
      end)

    assert log =~ "Claude renewal: supervision failed"
    refute log =~ "private-writer-output"
    assert_receive {:renewal, _, _, _}
  end

  for {fixture, warning} <- [
        {:missing, "spawn executable missing"},
        {:denied, "spawn permission denied"}
      ] do
    test "a #{fixture} renewal executable keeps the stale capacity result and failure receipt",
         ctx do
      fixture = unquote(fixture)
      warning = unquote(warning)
      private_binary = Path.join(ctx.home, "private-#{fixture}-vendor")
      File.mkdir_p!(ctx.home)

      if fixture == :denied do
        File.write!(private_binary, "#!/bin/sh\nexit 99\n")
        File.chmod!(private_binary, 0o600)
      end

      server =
        start_service(ctx, fn -> :ok end, fn [
                                               _helper,
                                               _mode,
                                               _identity,
                                               lease,
                                               _lock_flag,
                                               _lock,
                                               _receipt_flag,
                                               receipt | _
                                             ] = argv ->
          command =
            argv
            |> List.replace_at(0, @cli)
            |> List.replace_at(9, @cli)
            |> List.replace_at(-1, private_binary)

          assert {diagnostic, 1} =
                   System.cmd(hd(command), tl(command), stderr_to_stdout: true)

          assert File.read!(receipt) == "tightbeam-account-writer-v1\t#{lease}\t1\n"
          {diagnostic, 1}
        end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert %{status: "stale", sample: %{plan: "pro"}, error: %{code: "CREDENTIAL_EXPIRED"}} =
                   Refresh.read(server, ctx.id, :wait)
        end)

      assert log =~ "Claude renewal: #{warning}"
      refute log =~ private_binary
      refute log =~ ctx.home
      assert_receive {:renewal, _, _, _}

      assert {:ok, false} =
               DB.transaction(ctx.db, &AccountWriter.reserved?(&1, "claude:shared@#{ctx.host}"))
    end
  end

  test "an unresolved adapter prevents native renewal", ctx do
    HarnessProcess.prepare_launch(
      [
        cmd: ["ssh", "fixture-host", "exec", "/bin/true"],
        process_ssh: "fixture-host",
        process_helper: "/fixture/bin/tightbeam",
        process_identity_dir: ctx.base_dir,
        account_writer_lock: Homes.account_writer_lock(ctx.slot_home)
      ],
      ctx.db,
      {:claude, "shared", ctx.host}
    )

    server = start_service(ctx)

    assert %{status: "stale", sample: %{plan: "pro"}, error: %{code: "CREDENTIAL_EXPIRED"}} =
             Refresh.read(server, ctx.id, :wait)

    assert_receive {:read_only, _}
    refute_receive {:renewal, _, _, _}
  end

  test "expiry from a superseded login cannot trigger renewal", ctx do
    server = start_service(ctx, fn -> replace_home(ctx) end)

    assert %{status: "stale", sample: %{plan: "pro"}, error: %{code: "CREDENTIAL_CHANGED"}} =
             Refresh.read(server, ctx.id, :wait)

    assert_receive {:read_only, _}
    refute_receive {:renewal, _, _, _}
    assert %{error: nil} = Store.entry(ctx.db, ctx.id)
  end

  test "the writer rejects a stale sign-in generation and settles its reservation", ctx do
    obsolete = ProviderAccounts.get(ctx.db, ctx.id)
    replace_home(ctx)
    config = %{db: ctx.db, base_dir: ctx.base_dir, provider_accounts_enabled: true}

    assert {:error, :account_writer_target_changed} =
             Credentials.with_idle_account_writer(
               config,
               obsolete,
               fn _ -> flunk("a stale account snapshot must not build argv") end,
               run_command: fn _ -> flunk("a rejected writer must not launch") end
             )

    key = "claude:shared@#{ctx.host}"
    assert {:ok, {:ok, lease}} = AccountWriter.reserve(ctx.db, key)
    assert {:ok, true} = AccountWriter.settle(ctx.db, key, lease)
  end

  defp replace_home(ctx) do
    home = Homes.claude_epoch_home(ctx.slot_home, "replacement-epoch")

    assert {:ok, :ok} =
             ProviderAccounts.publish_claude_home(
               ctx.db,
               ctx.host,
               "shared",
               %{epoch: "replacement-epoch", path: home},
               nil
             )
  end

  defp start_service(ctx, before_read \\ fn -> :ok end, renewal_result \\ {"", 0}) do
    test = self()

    start_supervised!(
      {Service,
       %{
         db: ctx.db,
         base_dir: ctx.base_dir,
         provider_accounts_enabled: true,
         sh_out: fn ["sh", "-c", _redirect, "sh", "sh", "-c", command] ->
           send(test, {:read_only, command})
           before_read.()
           {~s({"error":{"code":"CREDENTIAL_EXPIRED"}}), 0}
         end,
         sh: fn
           ["cat", path] ->
             case File.read(path) do
               {:ok, bytes} -> {bytes, 0}
               {:error, :enoent} -> {"", 1}
             end

           [_helper, "harness-writer-revoke" | _] ->
             {"", 1}

           [
             helper,
             "harness-exec",
             _identity,
             lease,
             "--writer-lock",
             lock,
             "--writer-receipt",
             receipt,
             "--",
             helper,
             "capacity-probe",
             "--renew-claude",
             home,
             "claude"
           ] = argv ->
             assert %{error: %{code: "CREDENTIAL_EXPIRED"}} = Store.entry(ctx.db, ctx.id)
             File.mkdir_p!(Path.dirname(receipt))

             result =
               case renewal_result do
                 run when is_function(run, 1) ->
                   run.(argv)

                 {_output, status} = result ->
                   File.write!(receipt, "tightbeam-account-writer-v1\t#{lease}\t#{status}\n")
                   result
               end

             send(test, {:renewal, ctx.id, home, lock})
             result
         end
       }}
    )
  end
end
