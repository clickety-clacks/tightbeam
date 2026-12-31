defmodule Tightbeam.Harness.Intent do
  @moduledoc false

  alias Tightbeam.Harness.Support

  @heading "## Per-agent intent (intent.md; archetype instructions take precedence on conflict)"

  # Embedded into the harness's own reader, so a satellite reads its own workdir,
  # and neither projection nor the gateway ever owns the agent's file.
  def javascript do
    """
    function agentIntent(directory) {
      try {
        const text = readFileSync(join(directory, "intent.md"), "utf8");
        return text.trim() ? #{JSON.encode!(@heading)} + "\\n\\n" + text : "";
      } catch { return ""; }
    }
    """
  end

  def prompt_hook(cwd \\ nil) do
    directory = if cwd, do: JSON.encode!(cwd), else: "event.cwd || process.cwd()"

    script = """
    const {readFileSync}=require("node:fs"),{join}=require("node:path");
    #{javascript()}
    const event=JSON.parse(readFileSync(0,"utf8"));
    const text=agentIntent(#{directory});
    process.stdout.write(JSON.stringify(text ? {hookSpecificOutput:{hookEventName:event.hook_event_name,additionalContext:text}} : {}));
    """

    %{type: "command", command: "node -e " <> Support.shell_quote(script)}
  end

  def claude_hooks(cwd) do
    entry = [%{hooks: [prompt_hook(cwd)]}]
    # SessionStart also runs after in-conversation compaction. Prompt submission
    # picks up edits and identity refreshes while a conversation remains resident.
    %{SessionStart: entry, UserPromptSubmit: entry}
  end

  def antigravity_hook(cwd) do
    script = """
    import json
    from pathlib import Path
    try:
        text = (Path(#{JSON.encode!(cwd)}) / "intent.md").read_text(encoding="utf-8")
    except OSError:
        text = ""
    print(json.dumps({"injectSteps": [{"systemMessage": {"systemMessage": #{JSON.encode!(@heading)} + "\\n\\n" + text}}]} if text.strip() else {}))
    """

    %{
      "PreInvocation" => [
        %{"type" => "command", "command" => "python3 -I -c " <> Support.shell_quote(script)}
      ]
    }
  end
end
