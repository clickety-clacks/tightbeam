defmodule Tightbeam.Capacity.HarnessCapacityTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Harness, Placement, ProviderAccounts, Schema}
  alias Tightbeam.AccountWriter
  alias Tightbeam.Capacity.{Collector, Discovery, Service, Store}
  alias Tightbeam.Firehose.Hub
  alias Tightbeam.Harness.{Antigravity, Support}
  alias Tightbeam.Harness.Antigravity.Target

  @moduletag :tmp_dir

  # What `agy usage --json` prints for a signed-in account.
  @agy_usage JSON.encode!(%{
               "status" => "SUCCESS",
               "response" => "Gemini Models\tWeekly Limit Remaining\t12.5%",
               "command" => %{
                 "name" => "usage",
                 "data" => %{
                   "description" => "Account quota usage",
                   "groups" => [
                     %{
                       "name" => "Gemini Models",
                       "description" => "Models within this group: gemini",
                       "buckets" => [
                         %{
                           "id" => "gemini-weekly",
                           "name" => "Weekly Limit Remaining",
                           "window" => "weekly",
                           "remaining_fraction" => 0.125,
                           "reset_time" => "2026-12-21T03:47:07Z"
                         },
                         %{
                           "id" => "gemini-5h",
                           "name" => "Five Hour Limit Remaining",
                           "window" => "5h",
                           "remaining_fraction" => 0.73,
                           "reset_time" => "2026-12-18T01:18:39Z"
                         }
                       ]
                     },
                     %{
                       "name" => "Claude and GPT models",
                       "buckets" => [
                         %{
                           "id" => "3p-weekly",
                           "name" => "Weekly Limit Remaining",
                           "window" => "weekly",
                           "remaining_fraction" => 1.0,
                           "reset_time" => "2026-12-21T03:47:07Z"
                         }
                       ]
                     }
                   ]
                 }
               }
             })

  @satellite "satellite-host"
  @destination "fixture@worker"

  setup %{tmp_dir: base_dir} do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})
    :ok = Schema.ensure_all(db)
    :ok = ProviderAccounts.ensure_schema(db)
    :ok = ProviderAccounts.ensure_home_schema(db)
    :ok = Store.ensure_schema(db)
    :ok = AccountWriter.ensure_schema(db)

    %{db: db, base_dir: base_dir, host: Placement.local_host_name()}
  end

  test "every registered harness implements the capacity callbacks and says what it reports" do
    for module <- Harness.known() do
      Code.ensure_loaded!(module)
      assert function_exported?(module, :capacity_reporting?, 0), inspect(module)
      assert function_exported?(module, :capacity_usage, 2), inspect(module)
    end

    assert Harness.capacity_modules() == Enum.filter(Harness.all(), & &1.capacity_reporting?())

    for module <- Harness.known(), not module.capacity_reporting?() do
      assert {:unsupported, reason} = module.capacity_usage(%{}, %{})
      assert is_binary(reason) and reason != ""
    end
  end

  test "capacity tracking names no harness or provider" do
    names =
      Enum.flat_map(Harness.known(), fn module ->
        [
          Atom.to_string(module.id()),
          module.wire_name(),
          Atom.to_string(module.credential_provider())
        ]
      end)
      |> Enum.uniq()

    for file <- Path.wildcard("lib/tightbeam/capacity/**/*.ex"), name <- names do
      refute File.read!(file) =~ ~r/["':]#{Regex.escape(name)}\b/,
             "#{file} names the #{name} harness or provider"
    end
  end

  test "a registered adapter appears in capacity with no core change", ctx do
    now = System.system_time(:millisecond)

    {:ok, :ok} =
      ProviderAccounts.record_existing_shared(
        ctx.db,
        ctx.host,
        Harness.Fixture.credential_provider(),
        Harness.Fixture.id(),
        :subscription,
        "signed_in",
        "ok",
        now
      )

    home = Tightbeam.Homes.home_path(ctx.base_dir, ctx.host, :fixture, "shared")
    File.mkdir_p!(home)

    File.write!(
      Path.join(home, "fixture-capacity.json"),
      ~s({"sample":{"observedAt":1,"plan":"fixture-plan","windows":[{"id":"five_hour","name":"Five hour","scope":"account","usedPercent":40,"windowSeconds":18000,"resetAfterSeconds":3600}],"diagnostics":[]}})
    )

    start_service(ctx)

    assert {:ok, %{results: [result]}} = Service.usage(ctx.db, Service, :wait)
    assert result.status == "live"
    assert result.sample.plan == "fixture-plan"
    assert [%{id: "five_hour", used_percent: 40, window_seconds: 18_000}] = result.sample.windows

    assert %{providers: %{"fixture_provider" => %{accounts: %{"ready" => 1}}}} =
             Service.health(ctx.db)
  end

  test "a harness without usage reports the explicit unsupported error", ctx do
    now = System.system_time(:millisecond)

    {:ok, :ok} =
      ProviderAccounts.record_existing_shared(
        ctx.db,
        ctx.host,
        "opencode_go",
        "pi",
        :subscription,
        "signed_in",
        "ok",
        now
      )

    start_service(ctx)

    assert {:ok, %{results: [result]}} = Service.usage(ctx.db, Service, :wait)
    assert result.status == "error"
    assert %{code: "CAPACITY_UNSUPPORTED"} = result.error
  end

  describe "antigravity" do
    setup do
      previous = Application.get_env(:tightbeam, :antigravity_interactive)
      Application.put_env(:tightbeam, :antigravity_interactive, true)

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:tightbeam, :antigravity_interactive),
          else: Application.put_env(:tightbeam, :antigravity_interactive, previous)
      end)
    end

    test "registers the host's shared login and reports its model-group windows", ctx do
      config = satellite_config(ctx, @agy_usage)

      assert Antigravity in Harness.all()
      assert Antigravity in Harness.capacity_modules()
      assert Discovery.run(config) == 1
      assert Discovery.run(config) == 0

      account =
        ProviderAccounts.get(
          ctx.db,
          ProviderAccounts.shared_id(ctx.db, "antigravity", @satellite)
        )

      assert %{
               "provider" => "antigravity",
               "harness" => "antigravity",
               "label" => "default",
               "kind" => "subscription",
               "host" => @satellite
             } = account

      assert Enum.any?(ProviderAccounts.list(ctx.db), &(&1["id"] == account["id"]))
      assert ProviderAccounts.serving(ctx.db, "antigravity", @satellite) == nil

      start_supervised!({Service, config})
      assert {:ok, %{results: [result]}} = Service.usage(ctx.db, Service, :wait)
      assert result.status == "live"

      windows = Map.new(result.sample.windows, &{&1.id, &1})
      assert map_size(windows) == 3

      assert %{
               scope: "model",
               model: "Gemini Models",
               used_percent: 87.5,
               window_seconds: 604_800,
               resets_at: 1_797_824_827_000
             } = windows["gemini-weekly"]

      assert %{used_percent: 27.0, window_seconds: 18_000} = windows["gemini-5h"]
      assert %{model: "Claude and GPT models", used_percent: 0.0} = windows["3p-weekly"]

      assert %{providers: %{"antigravity" => %{accounts: %{"ready" => 1}}}} =
               Service.health(ctx.db)

      assert [%{windows: [_, _, _]}] = Service.history(ctx.db, account).samples
      assert %{} = Service.forecast(ctx.db, account)
    end

    test "usage reaches the selection store, history and the firehose", ctx do
      config = satellite_config(ctx, @agy_usage)
      assert Discovery.run(config) == 1

      account =
        ProviderAccounts.get(
          ctx.db,
          ProviderAccounts.shared_id(ctx.db, "antigravity", @satellite)
        )

      {:ok, target} = Placement.account_target(config, @satellite)

      outcome =
        Harness.capacity_usage(Antigravity, target, %{
          account: account,
          home: "/unused",
          probe_executable: "/unused"
        })

      hub = start_supervised!({Hub, name: nil, db: ctx.db})
      Hub.register(hub)
      now = System.system_time(:millisecond)
      id = account["id"]

      assert {:ok, _, _} = Collector.record(ctx.db, account, outcome, now, now, hub: hub)

      assert_receive {:firehose_notice,
                      %{"class" => "capacity.changed", "refs" => %{"accountId" => ^id}}}

      assert {:ok, rows} =
               DB.query(
                 ctx.db,
                 "SELECT windowId, windowScope, model, usedPercent FROM capacity_windows WHERE accountId = ?1 ORDER BY windowId",
                 [id]
               )

      assert rows == [
               ["3p-weekly", "model", "Claude and GPT models", 0.0],
               ["gemini-5h", "model", "Gemini Models", 27.0],
               ["gemini-weekly", "model", "Gemini Models", 87.5]
             ]

      assert [%{windows: [_, _, _]}] = Store.entry(ctx.db, id).history
    end

    test "a profile that still needs sign-in reports a re-sign-in error", ctx do
      signed_out = %{"exit" => 1, "output" => "Error: Please sign in to view account usage.\n"}

      assert {:error, %{code: "CREDENTIAL_MISSING"}} =
               Antigravity.Usage.decode(signed_out, 1)

      config = satellite_config(ctx, nil, signed_out)
      assert Discovery.run(config) == 1
      start_supervised!({Service, config})

      assert {:ok, %{results: [result]}} = Service.usage(ctx.db, Service, :wait)
      assert result.status == "error"
      assert %{code: "CREDENTIAL_MISSING"} = result.error

      assert %{providers: %{"antigravity" => %{accounts: %{"reauthRequired" => 1}}}} =
               Service.health(ctx.db)
    end

    test "the target helper runs the pinned binary's usage command", %{tmp_dir: dir} do
      home = Path.join(dir, "native-home")
      config = Path.join([home, ".gemini", "antigravity-cli"])

      for directory <- [home, Path.dirname(config), config] do
        File.mkdir_p!(directory)
        File.chmod!(directory, 0o700)
      end

      binary = Path.join(dir, "agy")
      stub = Path.join(dir, "agy-output.json")
      File.write!(stub, @agy_usage)

      script = """
      #!/bin/sh
      if [ "$1" = usage ] && [ "$2" = --json ]; then
        if [ -n "$AGY_STUB_SIGNED_OUT" ]; then
          echo "Error: Please sign in to view account usage. Launch the CLI without arguments to sign in."
          exit 1
        fi
        cat #{Support.shell_quote(stub)}
      else
        exit 2
      fi
      """

      File.write!(binary, script)
      File.chmod!(binary, 0o700)

      {os, 0} = System.cmd("uname", ["-s"])
      {cpu, 0} = System.cmd("uname", ["-m"])
      cpu = String.trim(cpu)
      cpu = if cpu == "aarch64", do: "arm64", else: cpu
      platform = String.downcase(String.trim(os)) <> "_" <> cpu
      digest = :crypto.hash(:sha256, script) |> Base.encode16(case: :lower)

      request = %{
        binary: binary,
        home: home,
        pins: %{digest => %{platform: platform, version: "1.5.22", args: ["acp"]}},
        environment: %{"PATH" => "/usr/bin:/bin", "HOME" => home}
      }

      assert {:ok, report} = Target.run(nil, "usage", request, &Support.system_cmd_out/1, 30_000)
      assert {:ok, %{windows: windows}} = Antigravity.Usage.decode(report, 1)
      assert Enum.map(windows, & &1.id) == ["gemini-weekly", "gemini-5h", "3p-weekly"]

      signed_out = put_in(request.environment["AGY_STUB_SIGNED_OUT"], "1")

      assert {:ok, report} =
               Target.run(nil, "usage", signed_out, &Support.system_cmd_out/1, 30_000)

      assert {:error, %{code: "CREDENTIAL_MISSING"}} = Antigravity.Usage.decode(report, 1)
    end
  end

  # A satellite host whose native profile is provisioned. The stub stands where
  # the ssh helper does, so the adapter's own request and decoding run as in
  # production while the pinned `agy` binary is replaced by its recorded output.
  defp satellite_config(ctx, usage_output, report \\ nil) do
    base = Path.join(ctx.base_dir, "satellite")

    {:ok, _} =
      Placement.register_host(ctx.db, @satellite, %{ssh: @destination, base_dir: base})

    helper = fn argv ->
      cond do
        "'usage'" in argv ->
          {JSON.encode!(report || %{"exit" => 0, "output" => usage_output}), 0}

        "'probe'" in argv ->
          {~s({"version":"1.5.22"}), 0}
      end
    end

    %{
      db: ctx.db,
      base_dir: ctx.base_dir,
      provider_accounts_enabled: true,
      sh: helper,
      sh_out: helper
    }
  end

  defp start_service(ctx) do
    start_supervised!(
      {Service, %{db: ctx.db, base_dir: ctx.base_dir, provider_accounts_enabled: true}}
    )
  end
end
