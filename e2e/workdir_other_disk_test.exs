# The workdir-other-disk area: an agent works in a workdir that is on another
# disk than the gateway's base directory, where a rename from one to the other
# fails; and an agent's recorded artifact is kept on a small disk.
#
# The packaged gateway, the harness and its adapter are real; the language model
# is the scripted server, which has the agent run the probe with its shell tool.
defmodule Tightbeam.E2E.WorkdirOtherDiskTest do
  use Tightbeam.E2E.Case, area: "workdir-other-disk"

  # Linux keeps some of these in memory, on a file system of their own. A sandbox
  # has its own `/dev`, so `/dev/shm` will not do.
  @elsewhere ~w(/tmp /var/tmp /run/lock)

  if :os.type() == {:unix, :linux} do
    import Tightbeam.E2E.Accounts

    alias Tightbeam.ClientE2E.SimClient
    alias Tightbeam.E2E.{ArchetypeSandbox, Sandbox}

    @moduletag timeout: 15 * 60_000
    @moduletag stands_in: "the language model"

    test "an agent starts and receives a file", context do
      {ctx, rows} = context |> journey_ctx() |> walk(["J0"])
      agent = spawn!(ctx, "plain")
      move_workdir!(ctx, agent)
      works!(ctx, agent, "plain")
      assert_rows(ctx, rows)
    end

    test "agents with and without a sandbox start and receive a file", context do
      {ctx, rows} =
        context
        |> journey_ctx(fn ctx ->
          ArchetypeSandbox.install_runtime!(ctx.base_dir)
          [ArchetypeSandbox.flag()]
        end)
        |> walk(["J0"])

      agent = spawn!(ctx, "plain")
      move_workdir!(ctx, agent)
      works!(ctx, agent, "plain")

      ArchetypeSandbox.publish!(
        ctx,
        "sandboxed",
        """
        [sandbox.network]
        domains = ["127.0.0.1:18080"]

        [sandbox.credentials]
        env = ["FAKE_MODEL_API_KEY"]
        """,
        &cli!(ctx, &1)
      )

      agent = spawn!(ctx, "sandboxed", ["--archetype", "sandboxed"])
      workdir = move_workdir!(ctx, agent)
      secret = Path.join(ctx.sandbox.dir, "secret")
      File.write!(secret, "secret")
      session_file = Path.join(workdir, ".tightbeam-session")
      File.ln_s!(secret, session_file)
      works!(ctx, agent, "sandboxed")
      assert File.lstat!(session_file).type == :regular
      assert File.read!(secret) == "secret"

      # Its conversation is where it finds it again.
      assert [_] = conversation = conversations(ctx, agent)
      {:ok, sandbox} = Sandbox.restart(ctx.sandbox)
      ctx = %{ctx | sandbox: sandbox, gateway: sandbox.gateway}
      wake(ctx, agent, "A")
      answered!(ctx, agent, "A")
      assert conversations(ctx, agent) == conversation
      assert_rows(ctx, rows)
    end

    # A laptop or small server whose disk never has 100 GiB free still keeps
    # what its agents record. The store's disk is a 1 GiB one of its own, so
    # how much the test host has free does not matter: 10% of it stays free by
    # default, and a floor set higher than the disk refuses every recording.
    test "an agent's recorded artifact is kept on a small disk", context do
      {ctx, rows} =
        context
        |> journey_ctx(fn ctx ->
          disk = Path.join(ctx.sandbox.dir, "small-disk")
          File.mkdir_p!(disk)
          [{"LOOPBACK_NS_SMALL_DISK", "1g:#{disk}"}, {"TIGHTBEAM_ARTIFACT_BLOB_ROOT", disk}]
        end)
        |> walk(["J0"])

      agent = spawn!(ctx, "recorder")
      work = decode(cli!(ctx, ["work-item-create", "--title", "Small disk reports"]))["id"]

      # With the default, the report is stored and reads back. Before 10 GiB
      # or 10% of the disk, 100 GiB had to stay free and this was refused.
      results = records!(ctx, agent, work, "default")
      assert {true, _, capacity} = results["capacity"], inspect(results, pretty: true)

      assert field(capacity, "freeBytes") <= 1024 * 1024 * 1024,
             "the store is not on the 1 GiB disk: #{inspect(capacity)}"

      # 10% of the disk, not 10 GiB and not 100 GiB.
      assert field(capacity, "freeFloorBytes") in 1..div(1024 * 1024 * 1024, 10),
             inspect(capacity)

      assert {true, _, recorded} = results["record"], inspect(results, pretty: true)
      assert recorded["custody"] == "pinned", inspect(recorded)
      assert {true, _, fetched} = results["read_back"], inspect(results, pretty: true)
      assert Base.decode64!(fetched["contentBase64"]) == "report default\n", inspect(fetched)

      # A sparse tmpfs advertises ample space without allocating it. The default
      # must expose that space beyond the former 64 GiB cap, and still store
      # and fetch the agent's report through the normal CLI flow.
      disk = Path.join(ctx.sandbox.dir, "small-disk")
      {:ok, sandbox} =
        Sandbox.restart(ctx.sandbox, fn -> :ok end, [
          {"LOOPBACK_NS_SMALL_DISK", "128g:#{disk}"}
        ])

      ctx = %{ctx | sandbox: sandbox, gateway: sandbox.gateway}
      results = records!(ctx, agent, work, "unlimited")
      assert {true, _, capacity} = results["capacity"], inspect(results, pretty: true)
      assert field(capacity, "effectiveLimitBytes") > 64 * 1024 * 1024 * 1024
      assert {true, _, recorded} = results["record"], inspect(results, pretty: true)
      assert recorded["custody"] == "pinned"
      assert {true, _, fetched} = results["read_back"], inspect(results, pretty: true)
      assert Base.decode64!(fetched["contentBase64"]) == "report unlimited\n"

      # A floor set higher than the whole disk is still honored.
      floor = 2 * 1024 * 1024 * 1024

      {:ok, sandbox} =
        Sandbox.restart(ctx.sandbox, fn -> :ok end, [
          {"TIGHTBEAM_ARTIFACT_BLOB_FREE_FLOOR_BYTES", Integer.to_string(floor)},
          {"LOOPBACK_NS_SMALL_DISK", "1g:#{disk}"}
        ])

      ctx = %{ctx | sandbox: sandbox, gateway: sandbox.gateway}
      results = records!(ctx, agent, work, "floor")
      assert {true, _, capacity} = results["capacity"], inspect(results, pretty: true)
      assert field(capacity, "freeFloorBytes") == floor, inspect(capacity)
      assert {false, output, refused} = results["record"], inspect(results, pretty: true)
      assert (refused && refused["code"]) == "artifact_store_full" or
               output =~ "artifact_store_full",
             output

      # An explicitly requested byte budget still constrains recording.
      {:ok, sandbox} =
        Sandbox.restart(ctx.sandbox, fn -> :ok end, [
          {"TIGHTBEAM_ARTIFACT_BLOB_BUDGET_BYTES", "1"},
          {"TIGHTBEAM_ARTIFACT_BLOB_FREE_FLOOR_BYTES", "0"}
        ])

      ctx = %{ctx | sandbox: sandbox, gateway: sandbox.gateway}
      results = records!(ctx, agent, work, "budget")
      assert {true, _, capacity} = results["capacity"], inspect(results, pretty: true)
      assert field(capacity, "effectiveLimitBytes") == 1
      assert {false, output, _} = results["record"], inspect(results, pretty: true)
      assert output =~ "artifact_store_full"

      assert_rows(ctx, rows)
    end

    # As a user would who keeps an agent's work on a larger disk.
    defp move_workdir!(ctx, agent) do
      disk = &File.stat!(&1).major_device
      folder = Enum.find(@elsewhere, &(File.dir?(&1) and disk.(&1) != disk.(ctx.base_dir)))
      assert folder, "none of #{inspect(@elsewhere)} is on another disk than #{ctx.base_dir}"
      name = "tightbeam-e2e-#{System.pid()}-#{System.unique_integer([:positive])}"
      other = Path.join(folder, name)
      File.mkdir!(other)
      on_exit(fn -> File.rm_rf!(other) end)
      workdir = workdir(ctx, agent)
      File.rm_rf!(workdir)
      File.mkdir_p!(Path.dirname(workdir))
      File.ln_s!(other, workdir)
      workdir
    end

    defp works!(ctx, agent, name) do
      checks = [
        file: "grep -x 'for #{name}' .tightbeam/attachments/*/*-note.txt",
        gateway: "tightbeam list",
        own_work: "echo work > work.txt"
      ]

      workdir = workdir(ctx, agent)
      results = probe!(ctx, agent, name, checks)

      assert ArchetypeSandbox.passed(results) == ~w(file gateway own_work),
             inspect(results, pretty: true)

      # Nothing is left of how the files got there.
      for left <- [".*.new", "/.tightbeam-*.new", "/.tightbeam/attachments/*/.*.new"],
          do: assert(Path.wildcard(workdir <> left, match_dot: true) == [])
    end

    # The agent runs `checks` with its shell tool, in a turn carrying a file
    # sent to it; returns each check's result.
    defp probe!(ctx, agent, name, checks) do
      workdir = workdir(ctx, agent)
      command = ArchetypeSandbox.write_probe!(workdir, name, checks)

      script!(ctx, [], [
        %{
          "id" => "probe-#{name}",
          "when" => %{"text" => "run probe #{name}"},
          "reply" => %{"shell" => command},
          "then" => %{"text" => "PROBED-#{name}"}
        }
      ])

      {:ok, client} = ctx.client |> SimClient.disconnect() |> SimClient.reconnect()
      {:ok, file} = SimClient.upload(client, "note.txt", "text/plain", "for #{name}\n")
      {:ok, _client, _id} = SimClient.post(client, agent, "Please run probe #{name}", [file])

      assert await(fn -> ArchetypeSandbox.results(workdir, name) != nil end),
             failure(ctx, "#{name} did not run its probe")

      ArchetypeSandbox.results(workdir, name)
    end

    # The agent records a file of its own as an artifact and reads its stored
    # contents back, with its shell tool; returns each step's result.
    defp records!(ctx, agent, work, name) do
      record =
        "tightbeam artifact-record --kind report --title 'Report #{name}' --work-item #{work} " <>
          "--path \"$PWD/#{name}-report.txt\""

      id = "s = sys.stdin.read(); print(json.loads(s[s.index('{'):])['artifactId'])"

      read_back =
        "tightbeam artifact-content-fetch \"$(python3 -c \"import json, sys; #{id}\" < #{name}.record)\""

      File.mkdir_p!(workdir(ctx, agent))
      File.write!(Path.join(workdir(ctx, agent), "#{name}-report.txt"), "report #{name}\n")

      checks = [
        capacity: "tightbeam artifact-content-capacity",
        record: record,
        read_back: read_back
      ]

      for {check, {passed?, output}} <- probe!(ctx, agent, name, checks),
          into: %{},
          do: {check, {passed?, output, decode(output)}}
    end

    # A field of the wire's JSON, whose keys are camelCase.
    defp field(map, key) do
      snake = key |> String.replace(~r/[A-Z]/, "_\\0") |> String.downcase()
      Map.get(map, key, Map.get(map, snake))
    end

    # The JSON a command printed, or nil.
    defp decode(output) do
      case :binary.match(output, "{") do
        {start, _} ->
          case JSON.decode(binary_part(output, start, byte_size(output) - start)) do
            {:ok, map} when is_map(map) -> map
            _ -> nil
          end

        :nomatch ->
          nil
      end
    end

    defp workdir(ctx, agent),
      do: Tightbeam.Placement.host_workdir_path(%{base_dir: ctx.base_dir}, agent)
  end
end
