defmodule Tightbeam.E2E.CodexListingEngineTest do
  # The Codex models Tightbeam lists are the ones its Codex sessions can run.
  #
  # A session runs the engine installed with the Codex adapter unless CODEX_PATH
  # names another, and never the `codex` on PATH. The packaged gateway, its
  # model listing and the bundled engine are real. The other engine is a
  # stand-in that offers the leg's model at `low` effort only, so the listed
  # efforts say which engine answered.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  alias Tightbeam.E2E
  alias Tightbeam.E2E.Sandbox

  @tag stands_in: "a second Codex engine that offers one model at one effort"
  test "Codex models are listed from the engine sessions launch", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    model = ctx.sandbox.harness.model
    without_codex = path_without_codex(ctx.sandbox.dir)
    other = other_engine!(ctx.sandbox.dir, model)

    {ctx, older_on_path} =
      listed_after_restart(ctx, model, [{"PATH", Path.dirname(other) <> ":" <> without_codex}])

    {ctx, none_on_path} = listed_after_restart(ctx, model, [{"PATH", without_codex}])
    {ctx, pinned} = listed_after_restart(ctx, model, [{"CODEX_PATH", other}])

    assert "medium" in older_on_path
    assert none_on_path == older_on_path
    assert pinned == ["low"]

    assert_rows(ctx, rows)
  end

  # The efforts listed for `model` by a gateway started with `env`.
  defp listed_after_restart(ctx, model, env) do
    # The gateway links a `codex` it found on PATH here at an earlier start.
    unlink = fn ->
      File.rm(Path.join(ctx.base_dir, "bin/codex"))
      :ok
    end

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, unlink, env)
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    {ctx, await_efforts(ctx, model, System.monotonic_time(:millisecond) + 180_000)}
  end

  defp await_efforts(ctx, model, deadline) do
    {out, code} =
      System.cmd(
        Path.join(ctx.base_dir, "bin/tightbeam"),
        ["list", "--as-user", ctx.client.user_id],
        cd: ctx.sandbox.dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ],
        stderr_to_stdout: true
      )

    models =
      with 0 <- code, {:ok, list} <- JSON.decode(out) do
        get_in(list, ["models", E2E.machine(), "codex"]) || []
      else
        _ -> []
      end

    case Enum.find(models, &(&1["id"] == model)) do
      %{"efforts" => [_ | _] = efforts} ->
        efforts

      _ ->
        if System.monotonic_time(:millisecond) > deadline,
          do: flunk("#{model} was not listed for Codex: #{String.slice(out, 0, 2_000)}")

        Process.sleep(1_000)
        await_efforts(ctx, model, deadline)
    end
  end

  # This run's PATH with no `codex` on it. A directory that holds one is
  # replaced by links to everything else in it.
  defp path_without_codex(sandbox_dir) do
    System.get_env("PATH")
    |> String.split(":", trim: true)
    |> Enum.with_index(fn dir, index ->
      if File.exists?(Path.join(dir, "codex")) do
        links = Path.join([sandbox_dir, "path", Integer.to_string(index)])
        File.mkdir_p!(links)

        for entry <- File.ls!(dir),
            entry != "codex",
            do: File.ln_s(Path.join(dir, entry), Path.join(links, entry))

        links
      else
        dir
      end
    end)
    |> Enum.join(":")
  end

  defp other_engine!(dir, model) do
    path = Path.join([dir, "other-codex", "codex"])
    File.mkdir_p!(Path.dirname(path))

    File.write!(path, """
    #!/usr/bin/env node
    if (process.argv[2] === "--version") {
      console.log("codex-cli 0.1.0");
    } else {
      const reply = (id, result) => console.log(JSON.stringify({id, result}));
      require("node:readline").createInterface({input: process.stdin}).on("line", line => {
        const {id, method} = JSON.parse(line);
        if (method === "initialize") reply(id, {userAgent: "codex/0.1.0"});
        if (method === "model/list") reply(id, {nextCursor: null, data: [{
          id: #{JSON.encode!(model)}, hidden: false,
          supportedReasoningEfforts: [{reasoningEffort: "low"}]
        }]});
      });
    }
    """)

    File.chmod!(path, 0o755)
    path
  end
end
