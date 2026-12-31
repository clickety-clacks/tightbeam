defmodule Tightbeam.E2E.ArchetypeSandboxSatelliteTest do
  # A sandboxed Claude agent on a machine that is not the gateway's: launched
  # over ssh, it reaches the gateway by the address the gateway advertises and is
  # held to its archetype's grants there. On a Mac, whether its sign-in is
  # readable is decided by that Mac, not the gateway's.
  #
  # The machine is a second base directory behind its own sshd on this machine.
  # On Linux its test belongs to the archetype-sandbox area instead.
  use Tightbeam.E2E.Case, area: "archetype-sandbox-macos", harnesses: ["claude"]

  if :os.type() in [{:unix, :darwin}, {:unix, :linux}] do
    import Tightbeam.E2E.Accounts

    alias Tightbeam.ClientE2E.Substrate
    alias Tightbeam.E2E
    alias Tightbeam.E2E.{ArchetypeSandbox, Sandbox, Satellite}

    @mac :os.type() == {:unix, :darwin}

    @moduletag timeout: 20 * 60_000

    if @mac do
      @moduletag stands_in:
                   "Anthropic endpoints, the Claude browser sign-in and its Keychain entry"

      test "a sandboxed agent runs over ssh, and only its own Mac's sign-in counts", context do
        {ctx, rows, satellite, placed} = runs_over_ssh!(context)

        # That Mac's sign-in moves to its Keychain. The gateway's has a file still.
        homes = Path.join(satellite.base, "homes/satellite/claude/.tightbeam/login-homes")
        assert [login] = Path.wildcard(homes <> "/*/.credentials.json", match_dot: true)
        claude_keychain_only!(login, shared())

        refused = spawn!(ctx, "refused", placed.("sandboxed"))
        wake(ctx, refused, "B")
        assert await(fn -> said(ctx, refused) =~ "[turn failed]" end), failure(ctx, "not refused")
        assert said(ctx, refused) =~ "Claude can't start in this archetype's sandbox on satellite"

        open = spawn!(ctx, "open", placed.("open"))
        wake(ctx, open, "C")
        answered!(ctx, open, "C")
        assert_rows(ctx, rows)
      end
    else
      @moduletag stands_in: "Anthropic endpoints and the Claude browser sign-in"

      @tag area: "archetype-sandbox"
      test "a sandboxed agent runs over ssh, held to its grants there", context do
        {ctx, rows, _satellite, _placed} = runs_over_ssh!(context)
        assert_rows(ctx, rows)
      end
    end

    # The scripted network sandbox on Linux has only a loopback of its own, and a
    # new one at each gateway start, so the satellite's sshd and the advertised
    # address are out of its reach. There the gateway runs beside its scripted
    # model server without it, as it does on macOS.
    defp source_opts do
      if @mac, do: [], else: [scripted: %{E2E.config().scripted | netns: false}]
    end

    # Launches the sandboxed agent over ssh, probes what it reaches, restarts the
    # gateway and retires it. Returns the context, J0's rows, the satellite and
    # the arguments that place an archetype's agent there.
    defp runs_over_ssh!(context) do
      address = address()

      ctx =
        journey_ctx(
          context,
          fn ctx ->
            {[{"PATH", path}], env} = ctx |> sign_in_shared!() |> Enum.split_with(&path?/1)
            satellite = Satellite.start!(path |> String.split(":") |> hd())
            send(self(), {:satellite, satellite})

            env ++
              [
                ArchetypeSandbox.flag(),
                {"PATH", satellite.bin <> ":" <> path},
                {"TIGHTBEAM_ADVERTISED_URL", "http://#{address}:#{ctx.sandbox.port}"}
              ]
          end,
          source_opts()
        )

      assert_received {:satellite, satellite}
      {ctx, rows} = walk(ctx, ["J0"])
      script!(ctx, [])

      over_ssh = [{"PATH", satellite.bin <> ":" <> System.get_env("PATH")}]

      cli!(
        ctx,
        ["assimilate", "satellite", "--name", "satellite", "--base-dir", satellite.base] ++
          ["--harness", "claude"],
        over_ssh
      )

      choose_sign_in!(ctx, shared())
      Satellite.cli!(satellite, ctx.client.user_id, ["onboard", "anthropic"])

      model = "127.0.0.1:#{ArchetypeSandbox.model_port(ctx)}"

      # The Claude on PATH is the stand-in for its sign-in, which runs the real one.
      grants = """
      [sandbox.files]
      read = [#{JSON.encode!(System.find_executable("claude"))}]

      [sandbox.network]
      domains = [#{JSON.encode!(model)}]
      """

      for {name, sandbox} <- [{"sandboxed", grants}, {"open", ""}] do
        ArchetypeSandbox.publish!(ctx, name, sandbox, &cli!(ctx, &1), ["satellite"])
      end

      placed = &["--host", "satellite", "--archetype", &1]
      agent = spawn!(ctx, "sandboxed", placed.("sandboxed"))

      workspace_failure!(ctx, satellite, placed)

      results =
        probe!(ctx, satellite, agent,
          gateway: "tightbeam list",
          gateway_address: "grep -F '#{address}' .tightbeam-session",
          no_proxy: "curl -sS -m 20 --noproxy '*' http://#{address}:#{ctx.sandbox.port}/version",
          gateway_files: "ls '#{ctx.base_dir}'",
          account_home: account_home(satellite)
        )

      assert ArchetypeSandbox.passed(results) == ~w(gateway gateway_address),
             inspect(results, pretty: true, limit: :infinity)

      # It comes back after a gateway restart, and leaves nothing when it retires.
      {:ok, sandbox} = Sandbox.restart(ctx.sandbox)
      ctx = %{ctx | sandbox: sandbox, gateway: sandbox.gateway}
      wake(ctx, agent, "A")
      answered!(ctx, agent, "A")
      assert processes(satellite) != []
      cli!(ctx, ["retire", "--session", agent])
      assert await(fn -> processes(satellite) == [] end), failure(ctx, "still running")
      {ctx, rows, satellite, placed}
    end

    # Fail only the workspace preparation command for two fresh agents. A task
    # crash opens a harness-health incident once two sessions on the same
    # harness and host report it. SSH, the gateway, adapter and model server
    # otherwise stay real.
    defp workspace_failure!(ctx, satellite, placed) do
      agents =
        for {name, letter} <- [{"workspace-failure", "W"}, {"workspace-failure-2", "X"}],
            do: {spawn!(ctx, name, placed.("open")), letter}

      ssh = Path.join(satellite.bin, "ssh")
      original = File.read!(ssh)
      armed = Path.join(satellite.dir, "fail-workspace")
      File.write!(armed, "")

      cases =
        Enum.map_join(agents, "\n", fn {agent, _letter} ->
          workdir = Tightbeam.Placement.host_workdir_path(%{base_dir: satellite.base}, agent)
          ~s(  *"mkdir -p #{workdir} &&"*\) if [ -f '#{armed}' ]; then exit 73; fi ;;)
        end)

      File.write!(ssh, """
      #!/bin/sh
      case "$*" in
      #{cases}
      esac
      #{String.replace_prefix(original, "#!/bin/sh\n", "")}
      """)

      explanation =
        "Tightbeam couldn't prepare the remote workspace on satellite (exit 73). The prompt wasn't sent."

      try do
        for {agent, letter} <- agents do
          wake(ctx, agent, letter)

          assert await(fn ->
                   Enum.any?(Substrate.messages(ctx.base_dir, agent), fn message ->
                     to_string(message["content"]) =~ explanation
                   end)
                 end), failure(ctx, "workspace failure explanation missing")

          # Read through the public CLI, rather than relying only on live events.
          transcript =
            cli!(ctx, ["transcript", "--session", agent, "--no-notices", "--format", "text"])

          assert transcript =~ explanation
          assert answers(ctx, agent, letter) == []
          refute Enum.any?(requests(ctx), &(&1["rule"] == "ask" <> letter))
        end

        assert [%{"id" => incident}] =
                 Substrate.query(ctx.base_dir, """
                 SELECT id FROM harness_health_incidents
                 WHERE host='satellite' AND failureClass='task_crash' AND state='open'
                 """)

        # A normal turn on the same harness and host resolves the incident and
        # redelivers the failed wakes.
        File.rm!(armed)
        restored = spawn!(ctx, "workspace-restored", placed.("open"))
        wake(ctx, restored, "Y")
        answered!(ctx, restored, "Y")

        for {agent, letter} <- agents, do: answered!(ctx, agent, letter)

        assert [%{"state" => "resolved"}] =
                 Substrate.query(
                   ctx.base_dir,
                   "SELECT state FROM harness_health_incidents WHERE id='#{incident}'"
                 )

        # Once recovery settles, each original wake has exactly one answer.
        for {agent, letter} <- agents do
          assert await(fn ->
                   Substrate.query(ctx.base_dir, """
                   SELECT seq FROM turns WHERE sessionKey='#{agent}'
                     AND status IN ('queued','running')
                   """) == []
                 end), failure(ctx, "workspace recovery did not settle")

          assert [_] = answers(ctx, agent, letter)

          # The turn's own request: Claude Code also sends side requests without tools.
          assert [_] =
                   Enum.filter(
                     requests(ctx),
                     &(&1["rule"] == "ask" <> letter and (&1["tools"] || []) != [])
                   )

          transcript =
            cli!(ctx, ["transcript", "--session", agent, "--no-notices", "--format", "text"])

          assert transcript =~ explanation
        end
      after
        File.rm(armed)
        File.write!(ssh, original)
      end
    end

    defp path?({name, _value}), do: name == "PATH"

    # An address of this machine that is not its loopback, as another would use.
    defp address do
      {:ok, interfaces} = :inet.getifaddrs()

      found =
        for {_name, options} <- interfaces,
            {:addr, {first, _, _, _} = address} <- options,
            first not in [127, 169],
            do: address |> :inet.ntoa() |> to_string()

      List.first(found) || flunk("this machine has no address besides its loopback")
    end

    # The satellite's account homes. On Linux the sandbox shows the folders above
    # what it binds in, and the agent's own conversation, which Claude keeps by
    # its workdir in the shared account's home: anything else there that is not a
    # folder, a link included, is reached.
    defp account_home(satellite) do
      homes = Path.join(satellite.base, "homes")

      if @mac,
        do: "ls '#{homes}'",
        else: """
        own="#{homes}/satellite/claude/projects/$(pwd -P | sed 's/[^A-Za-z0-9]/-/g')"
        find '#{homes}' ! -type d ! -path "$own/*" | grep .\
        """
    end

    defp probe!(ctx, satellite, agent, checks) do
      workdir = Tightbeam.Placement.host_workdir_path(%{base_dir: satellite.base}, agent)
      command = ArchetypeSandbox.write_probe!(workdir, "remote", checks)

      script!(ctx, [], [
        %{
          "id" => "probe",
          "when" => %{"text" => "run the probe"},
          "reply" => %{"shell" => command},
          "then" => %{"text" => "PROBED"}
        }
      ])

      cli!(ctx, ["wake", "--session", agent, "--prompt", "Please run the probe"])

      assert await(fn -> said(ctx, agent) =~ ~r/PROBED|\[turn failed\]/ end) and
               said(ctx, agent) =~ "PROBED",
             failure(ctx, "no probe: #{said(ctx, agent)}")

      ArchetypeSandbox.results(workdir, "remote") || flunk("the probe did not run")
    end

    defp said(ctx, agent) do
      ctx.base_dir
      |> Substrate.messages(agent)
      |> Enum.filter(&(&1["role"] == "assistant"))
      |> Enum.map_join("\n", & &1["content"])
    end

    # Every process of the agent's sandbox names what it was granted there, in the
    # `tightbeam sandbox-exec` command it runs under, bwrap's on Linux included.
    defp processes(satellite) do
      {out, 0} = System.cmd("ps", ["-A", "-ww", "-o", "command="])

      out
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ "sandbox-exec" and &1 =~ satellite.base))
    end
  end
end
