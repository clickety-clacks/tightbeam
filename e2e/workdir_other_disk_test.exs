# The workdir-other-disk area: an agent works in a workdir that is on another
# disk than the gateway's base directory, where a rename from one to the other
# fails.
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

      results = ArchetypeSandbox.results(workdir, name)

      assert ArchetypeSandbox.passed(results) == ~w(file gateway own_work),
             inspect(results, pretty: true)

      # Nothing is left of how the files got there.
      for left <- [".*.new", "/.tightbeam-*.new", "/.tightbeam/attachments/*/.*.new"],
          do: assert(Path.wildcard(workdir <> left, match_dot: true) == [])
    end

    defp workdir(ctx, agent),
      do: Tightbeam.Placement.host_workdir_path(%{base_dir: ctx.base_dir}, agent)
  end
end
