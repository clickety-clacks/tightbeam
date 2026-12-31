// Tightbeam's OpenCode plugin. OpenCode loads it once per session directory.
import { appendFileSync, readFileSync } from "node:fs"
import { spawn } from "node:child_process"
import { join } from "node:path"

const settings = JSON.parse(Buffer.from("__TIGHTBEAM_SETTINGS__", "base64").toString("utf8"))
const identity = "__TIGHTBEAM_IDENTITY__"

// OpenCode's own directories are for OpenCode. Programs the agent runs get the
// environment the user had.
const launch = JSON.parse(process.env.TIGHTBEAM_OPENCODE_PLUGIN ?? "null")
delete process.env.TIGHTBEAM_OPENCODE_PLUGIN
for (const [name, value] of Object.entries(launch?.original ?? {})) {
  if (value === null) delete process.env[name]
  else process.env[name] = value
}

// A provider can put the key it refused in its answer, so no key is written down.
const keys = launch
  ? Object.values(JSON.parse(readFileSync(launch.auth, "utf8")))
      .map((entry) => entry.key)
      .filter((key) => key !== "local")
  : []
const mask = (_name, value) =>
  typeof value === "string" ? keys.reduce((text, key) => text.split(key).join("[REDACTED]"), value) : value
const report = (event) => {
  if (launch) appendFileSync(launch.events, JSON.stringify(event, mask) + "\n")
}

// The names Tightbeam's rails match on.
const TOOLS = { bash: "Bash", edit: "Edit", write: "Write", read: "Read" }

function runHook(command, payload, directory) {
  return new Promise((resolve) => {
    const child = spawn("/bin/sh", ["-c", command], {
      cwd: directory,
      env: { ...process.env, TIGHTBEAM_SESSION_WORKDIR: directory },
      timeout: 30_000,
      killSignal: "SIGKILL",
    })
    let stdout = ""
    let stderr = ""
    child.stdout.on("data", (chunk) => (stdout += chunk))
    child.stderr.on("data", (chunk) => (stderr += chunk))
    child.on("error", (error) => resolve(error.message))
    child.on("close", (status) =>
      resolve(status === 0 ? null : (stderr || stdout).trim() || "Tightbeam rail hook failed closed."),
    )
    // A hook may answer without reading its input.
    child.stdin.on("error", () => {})
    child.stdin.end(payload)
  })
}

__TIGHTBEAM_INTENT_READER__

function guidance(directory) {
  try {
    return readFileSync(join(directory, identity), "utf8").replace(/^---\n[\s\S]*?\n---\n?/, "").trim()
  } catch {
    return ""
  }
}

export const Tightbeam = async ({ client, directory, serverUrl }) => {
  report({ type: "loaded", directory, server: String(serverUrl) })
  return {
    "tool.execute.before": async (call, output) => {
      const args = output.args ?? {}
      const name = TOOLS[call.tool] ?? call.tool
      const input = args.filePath === undefined ? args : { ...args, file_path: args.filePath }
      const payload = JSON.stringify({ tool_name: name, tool_input: input })
      for (const entry of settings?.hooks?.PreToolUse ?? []) {
        if (entry?.matcher !== name) continue
        for (const hook of entry.hooks ?? []) {
          if (hook?.type !== "command" || typeof hook.command !== "string") continue
          const refusal = await runHook(hook.command, payload, directory)
          if (refusal !== null) throw new Error(refusal)
        }
      }
    },
    "experimental.chat.system.transform": async (request, output) => {
      if (!request.sessionID) return
      const text = [guidance(directory), agentIntent(directory)].filter(Boolean).join("\n\n")
      if (!text) return
      // One system message: some local models refuse a second.
      output.system[0] = output.system[0] ? `${output.system[0]}\n\n${text}` : text
    },
    event: async ({ event }) => {
      const { sessionID, status, error } = event.properties ?? {}
      if (event.type === "session.error" && sessionID) report({ type: "error", sessionID, error })
      // OpenCode waits out a used-up plan for hours or days, and says nothing
      // meanwhile. It names an action for that and for no other retry.
      if (event.type !== "session.status" || status?.type !== "retry" || !status.action) return
      report({
        type: "limit",
        sessionID,
        message: status.message,
        provider: status.action.provider,
        // The message leaves the time out when the provider gave none, and then
        // `next` is only when OpenCode would try again.
        resetAt: /reset in \w/.test(status.message) ? status.next : null,
      })
      await client.session.abort({ path: { id: sessionID } })
    },
  }
}
