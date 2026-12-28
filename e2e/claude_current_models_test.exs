defmodule Tightbeam.E2E.ClaudeCurrentModelsTest do
  # The newest Claude models must run in Tightbeam: on the real Claude leg, the
  # provider's live catalog lists each one with its efforts and context, and a
  # session spawned on it with an effort answers a turn that Claude Code sent
  # to that exact model. Run explicitly with `real:claude:current-models`.
  use ExUnit.Case,
    async: true,
    parameterize: Tightbeam.E2E.real_selection_parameters("claude:current-models", ["claude"])

  import Tightbeam.E2E.Case

  @moduletag area: "core"
  @moduletag real_selection: "real:claude:current-models"

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E.Accounts

  @models [{"claude-opus-5-6", "high"}, {"claude-sonnet-5-6", "low"}]
  @efforts ["low", "medium", "high", "xhigh", "max"]

  test "a session on each newest Claude model answers a turn at its effort", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    for {model, effort} <- @models do
      listed = listed_model(ctx, model)
      assert listed, "the Claude catalog does not list #{model}: #{cli!(ctx, ["list"])}"

      assert Enum.sort(listed["efforts"] || []) == Enum.sort(@efforts) and
               listed["maxInputTokens"] == 1_000_000,
             "#{model} is listed with #{inspect(listed)}"

      word = "READY-" <> String.upcase(String.replace(model, "-", ""))

      spawned =
        ctx
        |> cli!([
          "spawn",
          "--display",
          "Model check #{model}",
          "--name",
          "e2e:#{model}",
          "--harness",
          "claude",
          "--model",
          model,
          "--effort",
          effort,
          "--key",
          "model-check-#{model}"
        ])
        |> JSON.decode!()

      session = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
      assert is_binary(session), "spawn on #{model} returned no session: #{inspect(spawned)}"

      cli!(ctx, ["wake", "--session", session, "--prompt", "Reply with only the word #{word}."])

      assert Accounts.await(fn -> answered?(ctx, session, word) end),
             "#{model} at #{effort} did not answer: " <>
               "#{inspect(Substrate.turns_for_session(ctx.base_dir, session))}\n" <>
               File.read!(ctx.gateway.log_path)

      assert sent_to?(ctx.sandbox.dir, model),
             "no Claude Code transcript records a reply from #{model}"

      IO.puts("e2e: #{model} effort #{effort} answered #{word} in session #{session}")
    end

    assert_rows(ctx, rows)
  end

  defp listed_model(ctx, model) do
    ctx
    |> cli!(["list"])
    |> JSON.decode!()
    |> get_in(["models", Tightbeam.E2E.machine(), "claude"])
    |> List.wrap()
    |> Enum.find(&(&1["model"] == model and &1["context"] in [nil, ""]))
  end

  defp answered?(ctx, session, word) do
    ctx.base_dir
    |> Substrate.messages(session)
    |> Enum.any?(&(&1["role"] == "assistant" and to_string(&1["content"]) =~ word))
  end

  # Claude Code writes each API reply, with the model that produced it, to its
  # session transcript.
  defp sent_to?(dir, model) do
    Path.join(dir, "**/*.jsonl")
    |> Path.wildcard(match_dot: true)
    |> Enum.any?(fn file ->
      file
      |> File.stream!()
      |> Enum.any?(&(&1 =~ ~s("model":"#{model}") and &1 =~ ~s("type":"assistant")))
    end)
  end

  defp cli!(ctx, args) do
    {out, code} =
      System.cmd(
        Path.join(ctx.base_dir, "bin/tightbeam"),
        args ++ ["--as-user", ctx.client.user_id],
        cd: ctx.sandbox.dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    out
  end
end
