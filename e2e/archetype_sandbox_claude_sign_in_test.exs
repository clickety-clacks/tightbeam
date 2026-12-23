defmodule Tightbeam.E2E.ArchetypeSandboxClaudeSignInTest do
  # On macOS, Claude may keep a subscription sign-in only in the Keychain, which a
  # sandboxed agent cannot read. Tightbeam refuses to start that agent and says
  # why, and the refusals do not hold the agents whose sign-in works.
  use Tightbeam.E2E.Case, area: "archetype-sandbox-macos", harnesses: ["claude"]

  if :os.type() == {:unix, :darwin} do
    import Tightbeam.E2E.Accounts

    alias Tightbeam.ClientE2E.Substrate
    alias Tightbeam.E2E
    alias Tightbeam.E2E.{ArchetypeSandbox, Sandbox}

    @moduletag timeout: 15 * 60_000
    @moduletag stands_in: "Anthropic endpoints, the Claude browser sign-in and its Keychain entry"

    test "sandboxed agents without a readable sign-in are refused, and others go on", context do
      {ctx, rows} = start_on_both(context)

      {:ok, sandbox} =
        Sandbox.restart(
          ctx.sandbox,
          fn -> ArchetypeSandbox.install_runtime!(ctx.base_dir) end,
          [ArchetypeSandbox.flag()]
        )

      ctx = %{ctx | sandbox: sandbox, gateway: sandbox.gateway}

      domain = "127.0.0.1:#{ArchetypeSandbox.model_port(ctx)}"

      # The Claude on PATH is the stand-in for its sign-in, which runs the real one.
      grants = """
      [sandbox.files]
      read = [#{JSON.encode!(System.find_executable("claude"))}]

      [sandbox.network]
      domains = [#{JSON.encode!(domain)}]
      """

      ArchetypeSandbox.publish!(ctx, "sandboxed", grants, &cli!(ctx, &1))

      # A sign-in gives the login a folder of its own, and Tightbeam then accepts
      # it with no file there.
      onboard!(ctx, shared())
      homes = Path.join([ctx.base_dir, "homes", E2E.machine(), "claude/.tightbeam/login-homes"])
      assert [login] = Path.wildcard(homes <> "/*/.credentials.json", match_dot: true)
      claude_keychain_only!(login, shared())

      open = spawn!(ctx, "open")
      wake(ctx, open, "A")
      answered!(ctx, open, "A")

      for {name, letter} <- [{"first", "B"}, {"second", "C"}] do
        agent = spawn!(ctx, name, ["--archetype", "sandboxed"])
        wake(ctx, agent, letter)

        assert await(fn -> said(ctx, agent) =~ "[turn failed]" end), failure(ctx, "not refused")
        said = said(ctx, agent)
        assert said =~ "Claude can't start in this archetype's sandbox"
        assert said =~ "the sign-in is probably in the macOS Keychain"
        assert said =~ "will also move to paid API use"
        assert answers(ctx, agent, letter) == []
      end

      assert Substrate.query(ctx.base_dir, "SELECT * FROM harness_health_incidents") == []
      wake(ctx, open, "D")
      answered!(ctx, open, "D")

      # The added account keeps its sign-in in a file, so the sandbox can read it.
      args = ["--archetype", "sandboxed", "--account", ctx.accounts[second()]]
      agent = spawn!(ctx, "with-a-file", args)
      wake(ctx, agent, "E")
      answered!(ctx, agent, "E")

      assert_rows(ctx, rows)
    end

    defp said(ctx, agent) do
      ctx.base_dir
      |> Substrate.messages(agent)
      |> Enum.filter(&(&1["role"] == "assistant"))
      |> Enum.map_join("\n", & &1["content"])
    end
  end
end
