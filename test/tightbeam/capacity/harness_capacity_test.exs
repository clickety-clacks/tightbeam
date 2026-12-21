defmodule Tightbeam.Capacity.HarnessCapacityTest do
  use Tightbeam.TestCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Tightbeam.{DB, Devices, Harness, Placement, ProviderAccounts, Schema}
  alias Tightbeam.AccountWriter
  alias Tightbeam.Capacity.{Service, Store}
  alias Tightbeam.Firehose.Hub
  alias Tightbeam.Harness.{Antigravity, Support}
  alias Tightbeam.Harness.Antigravity.Target
  alias Tightbeam.Wire.Router

  @moduletag :tmp_dir

  # What `agy usage --json` prints for a signed-in account, in the shape
  # recorded from agy 1.6.0: the CLI writes a whole remaining fraction as an
  # integer and leaves out the reset time of a window that has not started.
  @agy_usage JSON.encode!(%{
               "conversation_id" => "",
               "status" => "SUCCESS",
               "response" => "Gemini Models\tWeekly Limit Remaining\t12.5%",
               "duration_seconds" => 0,
               "num_turns" => 0,
               "usage" => %{
                 "input_tokens" => 0,
                 "output_tokens" => 0,
                 "thinking_tokens" => 0,
                 "cache_read_tokens" => 0,
                 "total_tokens" => 0
               },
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
                           "description" => "Weekly quota",
                           "window" => "weekly",
                           "remaining_fraction" => 0.125,
                           "reset_time" => "2026-12-21T03:47:07Z"
                         },
                         %{
                           "id" => "gemini-5h",
                           "name" => "Five Hour Limit Remaining",
                           "description" => "Five hour quota",
                           "window" => "5h",
                           "remaining_fraction" => 0.73,
                           "reset_time" => "2026-12-18T01:18:39Z"
                         }
                       ]
                     },
                     %{
                       "name" => "Claude and GPT models",
                       "description" => "Models within this group: third party",
                       "buckets" => [
                         %{
                           "id" => "3p-weekly",
                           "name" => "Weekly Limit Remaining",
                           "description" => "Weekly quota",
                           "window" => "weekly",
                           "remaining_fraction" => 1,
                           "reset_time" => "2026-12-24T16:31:20Z"
                         },
                         %{
                           "id" => "3p-5h",
                           "name" => "Five Hour Limit Remaining",
                           "description" => "Five hour quota",
                           "window" => "5h",
                           "remaining_fraction" => 0
                         }
                       ]
                     }
                   ]
                 }
               }
             })

  # The windows that reading becomes, as the capacity read shows them.
  @agy_windows [
    %{
      "id" => "gemini-weekly",
      "scope" => "model",
      "model" => "Gemini Models",
      "usedPercent" => 87.5,
      "windowSeconds" => 604_800,
      "resetsAt" => 1_797_824_827_000
    },
    %{
      "id" => "gemini-5h",
      "scope" => "model",
      "model" => "Gemini Models",
      "usedPercent" => 27.0,
      "windowSeconds" => 18_000,
      "resetsAt" => 1_797_556_719_000
    },
    %{
      "id" => "3p-weekly",
      "scope" => "model",
      "model" => "Claude and GPT models",
      "usedPercent" => 0.0,
      "windowSeconds" => 604_800,
      "resetsAt" => 1_798_129_880_000
    },
    %{
      "id" => "3p-5h",
      "scope" => "model",
      "model" => "Claude and GPT models",
      "usedPercent" => 100.0,
      "windowSeconds" => 18_000,
      "resetsAt" => nil
    }
  ]

  # What agy 1.6.0 reports for a profile that has never signed in, as the target
  # helper returns it: exit 1, nothing on stdout, the message on stderr.
  @signed_out %{
    "exit" => 1,
    "output" => "",
    "error" =>
      "Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.\n"
  }

  @cli_token "synthetic-capacity-auth"
  @satellite "satellite-host"
  @destination "fixture@worker"
  @later "later-host"
  @later_destination "fixture@later"
  @broken "broken-host"
  @broken_destination "fixture@broken"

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

  # The code a new harness would otherwise have to edit to report usage or to
  # register an account: capacity tracking and its views, the probe seam, the
  # capacity CLI, and the account functions on the registration and capacity
  # read path. A name is any registered harness id, wire name or credential
  # provider, matched case-insensitively.
  @scanned_files [
    "lib/tightbeam/harness/capacity_probe.ex",
    "lib/tightbeam/provider_account_rows.ex"
  ]
  @scanned_functions %{
    "lib/tightbeam/credentials.ex" =>
      ~w(account_harness account_target harness_id credential_path credential_filename)a,
    "lib/tightbeam/provider_accounts.ex" => ~w(record_existing_shared shared_id serving)a,
    "lib/tightbeam/wire/router.ex" =>
      ~w(account_read account_body provider_accounts_available capacity_read capacity_availability capacity_mode capacity_body capacity_server capacity_error)a
  }

  test "capacity and account registration name no harness or provider" do
    names =
      Harness.known()
      |> Enum.flat_map(fn module ->
        [Atom.to_string(module.id()), module.wire_name()] ++
          Enum.map(Harness.runtime_credential_providers(module), &Atom.to_string/1) ++
          [Atom.to_string(module.credential_provider())]
      end)
      |> Enum.uniq()

    pattern = ~r/\b(#{Enum.map_join(names, "|", &Regex.escape/1)})\b/i

    sources =
      for(
        file <- Path.wildcard("lib/tightbeam/capacity/**/*.ex") ++ @scanned_files,
        do: {file, File.read!(file)}
      ) ++
        [{"cli/src/capacity_cli.rs", rust_production_source("cli/src/capacity_cli.rs")}] ++
        for {file, functions} <- @scanned_functions,
            {name, source} <- function_sources(file, functions),
            do: {"#{file} #{name}", source}

    for {where, source} <- sources do
      refute source =~ pattern,
             "#{where} names #{inspect(Regex.run(pattern, source))} as a harness or provider"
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

    test "a live usage read admits a queued turn on a legacy unverified shared login", ctx do
      start_supervised!({Hub, name: Hub, db: ctx.db})
      Devices.add_user(ctx.db, "admin", true)
      config = satellite_config(ctx, @agy_usage)

      assert {:ok, :ok} =
               ProviderAccounts.record_existing_shared(
                 ctx.db,
                 @satellite,
                 "antigravity",
                 "antigravity",
                 :subscription,
                 "needs_sign_in",
                 "never_verified",
                 nil
               )

      id = ProviderAccounts.shared_id(ctx.db, "antigravity", @satellite)

      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 """
                 INSERT INTO sessions
                   (sessionKey,displayName,ownerUserId,origin,archetype,identityName,harness,
                    provider,model,thinkingLevel,host,createdAt,updatedAt)
                 VALUES ('discovered-login','Fixture','admin','user:admin','default','default',
                         'antigravity','antigravity','fixture-model','medium',?1,1,1)
                 """,
                 [@satellite]
               )

      {:appended, message} =
        Tightbeam.Projection.append(ctx.db, %{
          session_key: "discovered-login",
          role: "user",
          sender: "user:admin",
          content: "hello"
        })

      {:ok, seq} =
        Tightbeam.Ledger.enqueue(ctx.db, %{
          session_key: "discovered-login",
          message_id: message.id,
          origin: "user:admin",
          prompt: "hello"
        })

      assert :held = Tightbeam.Ledger.claim_next(ctx.db, "discovered-login", "fixture-lane", true)

      start_supervised!({Service, config})
      assert {200, %{"status" => "live"}} = get(ctx.db, "/api/capacity/#{id}?refresh=wait")

      assert %{"loginState" => "signed_in", "loginReason" => "ok", "signedInAt" => nil} =
               ProviderAccounts.get(ctx.db, id)

      assert {:ok, %{seq: ^seq, account_id: ^id}} =
               Tightbeam.Ledger.claim_next(ctx.db, "discovered-login", "fixture-lane", true)
    end

    test "the wire shows shared logins registered at start and on a later refresh cycle", ctx do
      start_supervised!({Hub, name: Hub, db: ctx.db})
      Devices.add_user(ctx.db, "admin", true)
      config = satellite_config(ctx, @agy_usage)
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

      pi = ProviderAccounts.shared_id(ctx.db, "pi", ctx.host)

      assert Antigravity in Harness.all()
      assert Antigravity in Harness.capacity_modules()

      # Capacity registers the satellite's shared login when it starts.
      start_supervised!({Service, config})
      first = await_shared(ctx.db, @satellite)

      # A host registered after start appears on the next refresh cycle, here the
      # one a sign-in notice brings forward, without a restart.
      later_base = Path.join(ctx.base_dir, "later")

      {:ok, _} =
        Placement.register_host(ctx.db, @later, %{ssh: @later_destination, base_dir: later_base})

      Service.account_changed(first, :signed_in)
      later = await_shared(ctx.db, @later)

      assert {200, %{"accounts" => accounts}} = get(ctx.db, "/api/accounts")
      accounts = Map.new(accounts, &{&1["id"], &1})

      for {id, host} <- [{first, @satellite}, {later, @later}] do
        assert %{
                 "provider" => "antigravity",
                 "harness" => "antigravity",
                 "label" => "default",
                 "kind" => "subscription",
                 "host" => ^host
               } = accounts[id]
      end

      assert {200, %{"results" => results}} = get(ctx.db, "/api/capacity?refresh=wait")
      results = Map.new(results, &{&1["accountId"], &1})

      for id <- [first, later] do
        assert %{"status" => "live", "sample" => %{"windows" => windows, "serving" => true}} =
                 results[id]

        assert by_id(windows, ~w(id scope model usedPercent windowSeconds resetsAt)) ==
                 by_id(@agy_windows, ~w(id scope model usedPercent windowSeconds resetsAt))
      end

      # The provider answered, so each found login is signed in and serves its host.
      for {id, host} <- [{first, @satellite}, {later, @later}] do
        assert %{"loginState" => "signed_in", "loginReason" => "ok", "signedInAt" => nil} =
                 ProviderAccounts.get(ctx.db, id)

        assert %{"accountId" => ^id, "revision" => revision} =
                 ProviderAccounts.serving(ctx.db, "antigravity", host)

        assert {:ok, {:ok, _revision}} = ProviderAccounts.use_account(ctx.db, id, revision)
      end

      assert {501, %{"error" => %{"code" => "CAPACITY_UNSUPPORTED"}}} =
               get(ctx.db, "/api/capacity/#{pi}")

      assert {200, forecast} = get(ctx.db, "/api/capacity/#{first}/forecast")
      assert %{"accountId" => ^first, "provider" => "antigravity"} = forecast
      assert forecast["historySampleCount"] >= 1

      forecast_fields = ~w(id usedPercent remainingPercent windowSeconds resetsAt generation)

      assert by_id(forecast["windows"], forecast_fields) ==
               by_id(
                 [
                   %{
                     "id" => "gemini-weekly",
                     "usedPercent" => 87.5,
                     "remainingPercent" => 12.5,
                     "windowSeconds" => 604_800,
                     "resetsAt" => 1_797_824_827_000,
                     "generation" => "reset:1797824827"
                   },
                   %{
                     "id" => "gemini-5h",
                     "usedPercent" => 27.0,
                     "remainingPercent" => 73.0,
                     "windowSeconds" => 18_000,
                     "resetsAt" => 1_797_556_719_000,
                     "generation" => "reset:1797556719"
                   },
                   %{
                     "id" => "3p-weekly",
                     "usedPercent" => 0.0,
                     "remainingPercent" => 100.0,
                     "windowSeconds" => 604_800,
                     "resetsAt" => 1_798_129_880_000,
                     "generation" => "reset:1798129880"
                   },
                   %{
                     "id" => "3p-5h",
                     "usedPercent" => 100.0,
                     "remainingPercent" => 0.0,
                     "windowSeconds" => 18_000,
                     "resetsAt" => nil,
                     "generation" => "unknown-reset"
                   }
                 ],
                 forecast_fields
               )

      assert {200, %{"providers" => %{"antigravity" => %{"accounts" => %{"ready" => 2}}}}} =
               get(ctx.db, "/api/capacity/health")

      # The service's own read publishes the change and keeps history.
      :ok = Hub.register(Hub)
      assert {:ok, %{results: _}} = Service.usage(ctx.db, Service, :wait)

      assert_receive {:firehose_notice,
                      %{"class" => "capacity.changed", "refs" => %{"accountId" => ^first}}}

      assert {:ok, rows} =
               DB.query(
                 ctx.db,
                 "SELECT windowId, windowScope, model, usedPercent FROM capacity_windows WHERE accountId = ?1 ORDER BY windowId",
                 [first]
               )

      assert rows == [
               ["3p-5h", "model", "Claude and GPT models", 100.0],
               ["3p-weekly", "model", "Claude and GPT models", 0.0],
               ["gemini-5h", "model", "Gemini Models", 27.0],
               ["gemini-weekly", "model", "Gemini Models", 87.5]
             ]

      assert [_ | _] = Store.entry(ctx.db, first).history
    end

    test "one host failing does not stop registration on the others", ctx do
      config = satellite_config(ctx, @agy_usage)

      {:ok, _} =
        Placement.register_host(ctx.db, @broken, %{
          ssh: @broken_destination,
          base_dir: Path.join(ctx.base_dir, "broken")
        })

      start_supervised!({Service, config})
      assert is_binary(await_shared(ctx.db, @satellite))
      assert ProviderAccounts.shared_id(ctx.db, "antigravity", @broken) == nil
    end

    test "a shared login signed in through Tightbeam is read from its login home", ctx do
      owner = self()
      config = satellite_config(ctx, @agy_usage)

      helper = fn argv ->
        if "'usage'" in argv, do: send(owner, {:usage_read, Enum.join(argv, " ")})
        config.sh.(argv)
      end

      config = %{config | sh: helper, sh_out: helper}
      start_supervised!({Service, config})
      shared = await_shared(ctx.db, @satellite)

      slot_home =
        Tightbeam.Homes.home_path(Path.join(ctx.base_dir, "satellite"), @satellite, :antigravity)

      home = Tightbeam.Homes.login_home(slot_home, "signed-in")

      {:ok, :ok} =
        ProviderAccounts.mark_signed_in(
          ctx.db,
          shared,
          %{"identityReason" => "not_checked"},
          :subscription,
          %{epoch: "signed-in", path: home}
        )

      flush_usage_reads()
      assert {:ok, %{results: [%{status: "live"}]}} = Service.usage(ctx.db, Service, :wait)
      assert_received {:usage_read, command}
      assert command =~ home
    end

    test "a profile that still needs sign-in reports a re-sign-in error", ctx do
      assert {:error, %{code: "CREDENTIAL_MISSING"}} = Antigravity.Usage.decode(@signed_out, 1)

      config = satellite_config(ctx, nil, @signed_out)
      start_supervised!({Service, config})
      await_shared(ctx.db, @satellite)

      assert {:ok, %{results: [result]}} = Service.usage(ctx.db, Service, :wait)
      assert result.status == "error"
      assert %{code: "CREDENTIAL_MISSING"} = result.error

      assert %{"loginState" => "unknown"} =
               ProviderAccounts.for_slot(ctx.db, @satellite, "antigravity", "shared")

      assert ProviderAccounts.serving(ctx.db, "antigravity", @satellite) == nil

      assert %{providers: %{"antigravity" => %{accounts: %{"reauthRequired" => 1}}}} =
               Service.health(ctx.db)
    end

    test "a bad or repeated bucket is skipped and reported, keeping the rest" do
      {:ok, reading} = JSON.decode(@agy_usage)

      groups =
        reading["command"]["data"]["groups"] ++
          [
            %{"name" => "Broken group"},
            %{
              "name" => "More models",
              "buckets" => [
                %{"id" => "gemini-weekly", "window" => "weekly", "remaining_fraction" => 0.5},
                %{"window" => "5h", "remaining_fraction" => 0.5},
                %{"id" => "null-fraction", "window" => "5h", "remaining_fraction" => nil},
                %{
                  "id" => "bad-reset",
                  "window" => "5h",
                  "remaining_fraction" => 0.5,
                  "reset_time" => "tomorrow"
                },
                %{"id" => "kept", "window" => "daily", "remaining_fraction" => 0.25}
              ]
            }
          ]

      report = usage_report(put_in(reading["command"]["data"]["groups"], groups))
      assert {:ok, sample} = Antigravity.Usage.decode(report, 1)

      assert Enum.map(sample.windows, & &1.id) ==
               ["gemini-weekly", "gemini-5h", "3p-weekly", "3p-5h", "kept"]

      assert %{used_percent: 87.5, model: "Gemini Models"} = hd(sample.windows)
      assert %{used_percent: 75.0, window_seconds: 86_400} = List.last(sample.windows)
      assert length(sample.diagnostics) == 5
      assert Enum.all?(sample.diagnostics, &(&1.code == "ANTIGRAVITY_USAGE_WINDOW_OMITTED"))

      nothing_decodes = put_in(reading["command"]["data"]["groups"], [%{"name" => "Broken"}])

      assert {:error, %{code: "UPSTREAM_CONTRACT_CHANGED"}} =
               Antigravity.Usage.decode(usage_report(nothing_decodes), 1)

      wrong_shape = put_in(reading["command"]["data"]["groups"], %{})

      assert {:error, %{code: "UPSTREAM_CONTRACT_CHANGED"}} =
               Antigravity.Usage.decode(usage_report(wrong_shape), 1)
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

      # Signed out, agy 1.6.0 exits 1 with its message on stderr and nothing on stdout.
      script = """
      #!/bin/sh
      if [ "$1" = usage ] && [ "$2" = --json ]; then
        if [ -n "$AGY_STUB_SIGNED_OUT" ]; then
          printf '%s\\n' #{Support.shell_quote(String.trim_trailing(@signed_out["error"]))} >&2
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
      assert Enum.map(windows, & &1.id) == ["gemini-weekly", "gemini-5h", "3p-weekly", "3p-5h"]

      signed_out = put_in(request.environment["AGY_STUB_SIGNED_OUT"], "1")

      assert {:ok, report} =
               Target.run(nil, "usage", signed_out, &Support.system_cmd_out/1, 30_000)

      assert report == @signed_out
      assert {:error, %{code: "CREDENTIAL_MISSING"}} = Antigravity.Usage.decode(report, 1)
    end
  end

  # Satellite hosts whose native profile is provisioned. The stub stands where
  # the ssh helper does, so the adapter's own request and decoding run as in
  # production while the pinned `agy` binary is replaced by its recorded output.
  # Any command for the broken host raises.
  defp flush_usage_reads do
    receive do
      {:usage_read, _} -> flush_usage_reads()
    after
      0 -> :ok
    end
  end

  defp satellite_config(ctx, usage_output, report \\ nil) do
    base = Path.join(ctx.base_dir, "satellite")

    {:ok, _} =
      Placement.register_host(ctx.db, @satellite, %{ssh: @destination, base_dir: base})

    helper = fn argv ->
      cond do
        Enum.any?(argv, &String.contains?(&1, @broken_destination)) ->
          raise "the broken host cannot be reached"

        "'usage'" in argv ->
          {JSON.encode!(report || usage_report(usage_output)), 0}

        "'probe'" in argv ->
          {~s({"version":"1.5.22"}), 0}

        # No machine-default sign-in recorded its login home on this host.
        "cat" in argv ->
          {"", 1}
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

  # The named fields of each window, in id order.
  defp by_id(windows, keys),
    do:
      windows
      |> Enum.map(fn window -> Map.new(keys, &{&1, window[&1]}) end)
      |> Enum.sort_by(& &1["id"])

  defp usage_report(output) when is_binary(output),
    do: %{"exit" => 0, "output" => output, "error" => ""}

  defp usage_report(reading), do: usage_report(JSON.encode!(reading))

  defp await_shared(db, host, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    case ProviderAccounts.shared_id(db, "antigravity", host) do
      nil ->
        assert System.monotonic_time(:millisecond) < deadline,
               "no shared Antigravity account was registered for #{host}"

        Process.sleep(20)
        await_shared(db, host, deadline)

      id ->
        id
    end
  end

  defp get(db, path) do
    response =
      conn(:get, path)
      |> put_req_header("authorization", "Bearer " <> @cli_token)
      |> Router.call(Router.init(db: db, cli_token: @cli_token, provider_accounts_enabled: true))

    {response.status, JSON.decode!(response.resp_body)}
  end

  defp start_service(ctx) do
    start_supervised!(
      {Service, %{db: ctx.db, base_dir: ctx.base_dir, provider_accounts_enabled: true}}
    )
  end

  # Every clause of the named functions, as source.
  defp function_sources(file, names) do
    {:ok, ast} = file |> File.read!() |> Code.string_to_quoted()

    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {kind, _, [head | _]} = node, acc when kind in [:def, :defp] ->
          name =
            case head do
              {:when, _, [{name, _, _} | _]} -> name
              {name, _, _} -> name
            end

          if name in names, do: {node, [{name, Macro.to_string(node)} | acc]}, else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    for name <- names do
      assert Enum.any?(found, &(elem(&1, 0) == name)), "#{file} no longer defines #{name}"
    end

    found
  end

  # The shipped part of a Rust source file: everything before its test module.
  defp rust_production_source(file) do
    [source | _] = file |> File.read!() |> String.split("#[cfg(test)]", parts: 2)
    source
  end
end
