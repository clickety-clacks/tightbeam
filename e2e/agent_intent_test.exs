defmodule Tightbeam.E2E.AgentIntentTest do
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["claude", "codex"]

  alias Tightbeam.ClientE2E.{Journeys, Substrate}
  alias Tightbeam.E2E.Scripted

  @heading "Per-agent intent (intent.md; archetype instructions take precedence on conflict)"
  @initial "Intent journey initial instruction: preserve the blue notebook and literal $$ $& $` $' tokens."
  @compacted "Intent journey edited instruction: preserve the amber notebook."
  @refreshed "Intent journey refreshed instruction: preserve the violet notebook."

  test "live intent reaches start and compaction and survives served identity refresh", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    workdir = Tightbeam.Placement.host_workdir_path(%{base_dir: ctx.base_dir}, ctx.main_key)
    path = Path.join(workdir, "intent.md")
    File.mkdir_p!(workdir)
    File.write!(path, @initial <> "\n")

    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" => [],
      "default" => %{"text" => "OK"},
      "probes" => %{
        "heading" => @heading,
        "initial" => @initial,
        "compacted" => @compacted,
        "refreshed" => @refreshed
      }
    })

    {ctx, start_row} = turn_with_intent(ctx, "Start the notebook journey.", "initial")
    assert File.read!(path) == @initial <> "\n"
    if ctx.leg.harness == "codex", do: assert_codex_session_start!(ctx, workdir)

    # The new bytes never occur in a chat message or scripted reply. Only a
    # fresh read of the agent-owned file can put them in a model request.
    File.write!(path, @compacted <> "\n")

    {ctx, compact_row} =
      Journeys.turn_completes(ctx, ctx.main_key, "/compact", "compact", "compact", "intent")

    assert Substrate.query(ctx.base_dir, """
           SELECT id FROM messages
           WHERE sessionKey='#{ctx.main_key}' AND markerKind='context-compacted'
           """) != [],
           "the harness did not establish compaction"

    {ctx, after_compact} = turn_with_intent(ctx, "Continue the notebook journey.", "compacted")
    assert File.read!(path) == @compacted <> "\n"

    # Publish a real identity revision and apply it, rather than merely
    # checking that an already-current identity is a no-op.
    manual = Path.join([ctx.base_dir, "identity", "guidance", "operating-manual.md"])
    edited = Path.join(ctx.sandbox.tmp, "intent-refresh-manual.md")
    File.write!(edited, File.read!(manual) <> "\nIntent journey identity refresh.\n")
    File.write!(path, @refreshed <> "\n")
    cli!(ctx, ["identity", "edit", "--operating-manual", "--file", edited])
    cli!(ctx, ["identity", "apply", "--all"])
    assert File.read!(path) == @refreshed <> "\n"
    {ctx, refresh_row} = turn_with_intent(ctx, "Finish the notebook journey.", "refreshed")
    assert File.read!(path) == @refreshed <> "\n"

    assert_rows(ctx, rows ++ [start_row, compact_row, after_compact, refresh_row])
  end

  defp turn_with_intent(ctx, prompt, probe) do
    before = length(Scripted.requests(ctx.sandbox.scripted))
    {ctx, row} = Journeys.turn_completes(ctx, ctx.main_key, prompt, probe, probe, "intent")

    requests = ctx.sandbox.scripted |> Scripted.requests() |> Enum.drop(before)

    assert Enum.any?(requests, fn request ->
             probes = request["probes"] || []
             probe in probes and "heading" in probes
           end),
           "fresh #{probe} intent and precedence heading never reached the model"

    {ctx, row}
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

    assert code == 0, "identity command failed: #{out}"
    JSON.decode!(out)
  end

  # Check the packaged, projected SessionStart command in isolation: the
  # UserPromptSubmit hook must not mask literal replacement-token corruption.
  defp assert_codex_session_start!(ctx, workdir) do
    handler =
      Path.wildcard(Path.join(ctx.base_dir, "homes/**/hooks.json"))
      |> Enum.find_value(fn path ->
        settings = path |> File.read!() |> JSON.decode!()
        get_in(settings, ["hooks", "SessionStart", Access.at(0), "hooks", Access.at(0)])
      end)

    assert is_map(handler), "no projected Codex SessionStart hook found"

    snapshot =
      Path.wildcard(Path.join(ctx.base_dir, "codex-context/*"))
      |> Enum.find(fn path -> Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, Path.basename(path)) end)

    assert is_binary(snapshot), "no projected Codex identity snapshot found"
    event = Path.join(ctx.sandbox.tmp, "intent-session-start.json")

    File.write!(
      event,
      JSON.encode!(%{
        session_id: Path.basename(snapshot),
        cwd: workdir,
        hook_event_name: "SessionStart",
        source: "compact"
      })
    )

    {output, code} =
      System.cmd(
        "/bin/sh",
        ["-c", "exec " <> handler["command"] <> " < \"$1\"", "sh", event],
        cd: workdir,
        env: [
          {"TIGHTBEAM_HOME", ctx.base_dir},
          {"TIGHTBEAM_SESSION_IDENTITY_DIR", Path.dirname(snapshot)}
        ]
      )

    assert code == 0, "emitted SessionStart command failed: #{output}"
    text = get_in(JSON.decode!(output), ["hookSpecificOutput", "additionalContext"])
    assert is_binary(text), "SessionStart did not emit its identity: #{output}"
    assert text =~ @initial <> "\n", "SessionStart changed literal dollar-bearing Markdown"
    assert text =~ @heading
  end
end
