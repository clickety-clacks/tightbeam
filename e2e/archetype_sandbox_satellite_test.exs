defmodule Tightbeam.E2E.ArchetypeSandboxSatelliteTest do
  # A sandboxed Claude agent on a Mac that is not the gateway's: launched over
  # ssh, it reaches the gateway by the address the gateway advertises, and
  # whether its sign-in is readable is decided by that Mac, not the gateway's.
  #
  # The Mac is a second base directory behind its own sshd on this machine.
  use Tightbeam.E2E.Case, area: "archetype-sandbox-macos", harnesses: ["claude"]

  if :os.type() == {:unix, :darwin} do
    import Tightbeam.E2E.Accounts

    alias Tightbeam.ClientE2E.Substrate
    alias Tightbeam.E2E.{ArchetypeSandbox, Sandbox, Satellite}

    @moduletag timeout: 20 * 60_000
    @moduletag stands_in: "Anthropic endpoints, the Claude browser sign-in and its Keychain entry"

    test "a sandboxed agent runs over ssh, and only its own Mac's sign-in counts", context do
      address = address()

      ctx =
        journey_ctx(context, fn ctx ->
          {[{"PATH", path}], env} = ctx |> sign_in_shared!() |> Enum.split_with(&path?/1)
          satellite = Satellite.start!(path |> String.split(":") |> hd())
          send(self(), {:satellite, satellite})

          env ++
            [
              ArchetypeSandbox.flag(),
              {"PATH", satellite.bin <> ":" <> path},
              {"TIGHTBEAM_ADVERTISED_URL", "http://#{address}:#{ctx.sandbox.port}"}
            ]
        end)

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

      # Assimilation installs the newest adapter, this the one the gateway needs.
      cli!(ctx, ["update-clients"], over_ssh)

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

      results =
        probe!(ctx, satellite, agent,
          gateway: "tightbeam list",
          gateway_address: "grep -F '#{address}' .tightbeam-session",
          no_proxy: "curl -sS -m 20 --noproxy '*' http://#{address}:#{ctx.sandbox.port}/version",
          gateway_files: "ls '#{ctx.base_dir}'",
          account_home: "ls '#{satellite.base}/homes'"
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

    # Every process of the agent's sandbox names what it was granted there.
    defp processes(satellite) do
      {out, 0} = System.cmd("ps", ["-A", "-ww", "-o", "command="])

      out
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ "sandbox-exec" and &1 =~ satellite.base))
    end
  end
end
