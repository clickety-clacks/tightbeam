#!/usr/bin/env node
"use strict";

const fs = require("node:fs");
const path = require("node:path");

const root = process.env.TB_PACKAGED_SMOKE_ROOT;
if (!root || __filename !== path.join(root, "tools", "claude")) process.exit(64);

const args = process.argv.slice(2).join(" ");
if (args === "--version") {
  console.log("2.1.328 (synthetic smoke CLI)");
  process.exit(0);
}

const home = process.env.CLAUDE_CONFIG_DIR;
const loginHomes = path.join(root, "base", "homes", "packaged-smoke", "claude",
  ".tightbeam", "login-homes");
if (!home || path.dirname(home) !== loginHomes || fs.realpathSync(home) !== home) process.exit(64);

const marker = path.join(home, "synthetic-login");
switch (args) {
  case "auth login --claudeai":
    fs.writeFileSync(marker, "", { mode: 0o600, flag: "wx" });
    break;
  case "auth status --json":
    if (!fs.existsSync(marker)) process.exit(1);
    console.log(JSON.stringify({
      loggedIn: true,
      authMethod: "claude.ai",
      apiProvider: "firstParty",
      configDirectory: home,
    }));
    break;
  default:
    process.exit(64);
}
