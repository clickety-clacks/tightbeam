defmodule Tightbeam.E2E.ArchetypeSandboxAntigravityTest do
  # A sandboxed Antigravity agent on macOS. Its CLI is the real pinned one, signed
  # in to the scripted model with a placeholder key, so it needs no leg of its own.
  use Tightbeam.E2E.Case, area: "archetype-sandbox-macos", harnesses: ["claude"]

  if :os.type() == {:unix, :darwin} do
    import Tightbeam.E2E.Accounts

    alias Tightbeam.ClientE2E.Substrate
    alias Tightbeam.E2E.{Antigravity, ArchetypeSandbox}

    @moduletag timeout: 15 * 60_000
    @moduletag stands_in: "Gemini's API and the Google sign-in"

    test "a sandboxed Antigravity agent works within its grants", context do
      agy = Antigravity.install!()

      ctx =
        journey_ctx(context, fn ctx ->
          ArchetypeSandbox.install_runtime!(ctx.base_dir)
          File.mkdir_p!(profile(ctx))

          for dir <- ["", ".gemini", ".gemini/antigravity-cli"],
              do: ctx |> native() |> Path.join(dir) |> File.chmod!(0o700)

          File.write!(token(ctx), ~s({"access_token":"e2e","refresh_token":"e2e"}))
          File.chmod!(token(ctx), 0o600)

          [
            ArchetypeSandbox.flag(),
            {"TIGHTBEAM_ANTIGRAVITY_INTERACTIVE", "true"},
            {"TIGHTBEAM_ANTIGRAVITY_CLI", agy},
            {"TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME", native(ctx)}
          ]
        end)

      {ctx, rows} = walk(ctx, ["J0"])
      outside = Path.join(ctx.sandbox.dir, "outside")
      for name <- ~w(granted hidden), do: File.mkdir_p!(Path.join(outside, name))
      for name <- ~w(granted hidden), do: File.write!(Path.join([outside, name, "file"]), name)

      ArchetypeSandbox.publish!(
        ctx,
        "sandboxed",
        "[sandbox.files]\nread = [#{JSON.encode!(Path.join(outside, "granted"))}]",
        &cli!(ctx, &1)
      )

      checks = [
        gateway: "tightbeam list",
        own_files: "echo mine > own.txt && cat own.txt",
        granted_read: "cat '#{outside}/granted/file'",
        write_to_read_grant: "touch '#{outside}/granted/new'",
        other_folder: "cat '#{outside}/hidden/file'",
        gateway_files: "test -r '#{ctx.base_dir}/gateway.json'",
        other_workdirs: "ls '#{ctx.base_dir}/work'",
        account_sign_in: "cat '#{token(ctx)}'"
      ]

      ctx = put_in(ctx.leg.harness, "antigravity")
      model = ["--model", Antigravity.model(&cli!(ctx, &1))]
      open = spawn!(ctx, "open", model)
      assert ArchetypeSandbox.passed(probe!(ctx, open, "open", checks)) == names(checks)

      sandboxed = spawn!(ctx, "sandboxed", model ++ ["--archetype", "sandboxed"])
      results = probe!(ctx, sandboxed, "sandboxed", checks)

      assert ArchetypeSandbox.passed(results) == ~w(gateway granted_read own_files),
             inspect(results, pretty: true, limit: :infinity)

      assert_rows(ctx, rows)
    end

    defp names(checks), do: checks |> Keyword.keys() |> Enum.map(&to_string/1) |> Enum.sort()
    defp native(ctx), do: ctx.sandbox.dir |> Path.join("antigravity-home") |> Path.expand()
    defp profile(ctx), do: Path.join(native(ctx), ".gemini/antigravity-cli")
    defp token(ctx), do: Path.join(profile(ctx), "antigravity-oauth-token")

    defp probe!(ctx, agent, name, checks) do
      workdir = Tightbeam.Placement.host_workdir_path(%{base_dir: ctx.base_dir}, agent)
      command = ArchetypeSandbox.write_probe!(workdir, name, checks)

      script!(ctx, [], [
        %{
          "id" => "probe-#{name}",
          "when" => %{"text" => "run probe #{name}"},
          "reply" => %{"shell" => command},
          "then" => %{"text" => "PROBED-#{name}"}
        }
      ])

      cli!(ctx, ["wake", "--session", agent, "--prompt", "Please run probe #{name}"])

      assert await(fn -> said(ctx, agent) =~ ~r/PROBED-#{name}|\[turn failed\]/ end) and
               said(ctx, agent) =~ "PROBED-#{name}",
             failure(ctx, "#{name} did not finish its probe: #{said(ctx, agent)}")

      ArchetypeSandbox.results(workdir, name) || flunk("#{name} did not run its probe")
    end

    defp said(ctx, agent) do
      ctx.base_dir
      |> Substrate.messages(agent)
      |> Enum.filter(&(&1["role"] == "assistant"))
      |> Enum.map_join("\n", & &1["content"])
    end
  end
end
