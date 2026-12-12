#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// POSIX selection excerpt from @agentclientprotocol/codex-acp 2.13.0.
// npm dist/index.js SHA-256 a1c465ed2667750c1edf30dd459889bb975f7e011a48ea5f64463687ffe4a23b.
// Upstream gitHead 71ac83e8f1cef0ebf2d9d4187c534c8005ac2dd2.
// Function bodies below and the spawn prefix are verbatim. Only ACP/IO plumbing
// is replaced. This fixture starts a distinguishable offline engine, not a provider.
import {spawn} from "node:child_process";
import {createRequire} from "node:module";
const require2 = createRequire(import.meta.url);
const NO_PROVIDER_STARTUP_CONFIG = {args: [], env: {}};

function configOverride(key, value) {
  return ["-c", `${key}=${toToml(value)}`];
}

function toToml(value) {
  if (Array.isArray(value)) return `[${value.map(toToml).join(", ")}]`;
  if (value !== null && typeof value === "object") {
    return `{ ${Object.entries(value).map(([key, item]) => `${JSON.stringify(key)} = ${toToml(item)}`).join(", ")} }`;
  }
  return JSON.stringify(value);
}

function isJsonObject4(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function mergeGatewayConfig(config2, gatewayConfig) {
  if (gatewayConfig !== null) {
    const newConfig = { ...config2 };
    if (!newConfig["model_providers"] || typeof newConfig["model_providers"] !== "object") {
      newConfig["model_providers"] = {};
    } else {
      newConfig["model_providers"] = { ...newConfig["model_providers"] };
    }
    newConfig["model_providers"][gatewayConfig.modelProvider] = gatewayConfig.config;
    return newConfig;
  } else {
    return config2;
  }
}

function providerStartupConfig(modelProvider, config2, gatewayConfig) {
  const configuredProvider = typeof config2["model_provider"] === "string" ? config2["model_provider"] : null;
  const effectiveProvider = gatewayConfig?.modelProvider ?? modelProvider ?? configuredProvider;
  if (effectiveProvider === null) return NO_PROVIDER_STARTUP_CONFIG;
  const args = configOverride("model_provider", effectiveProvider);
  const providers = mergeGatewayConfig(config2, gatewayConfig)["model_providers"];
  const providerDefinition = isJsonObject4(providers) ? providers[effectiveProvider] : void 0;
  if (!isJsonObject4(providerDefinition)) return { args, env: {} };
  const { http_headers: headers, ...provider } = providerDefinition;
  const env = {};
  const envHeaders = isJsonObject4(provider["env_http_headers"]) ? { ...provider["env_http_headers"] } : {};
  if (isJsonObject4(headers)) {
    for (const [name, value] of Object.entries(headers)) {
      if (typeof value !== "string") continue;
      const variable = `CODEX_ACP_PROVIDER_HEADER_${Object.keys(env).length}`;
      env[variable] = value;
      envHeaders[name] = variable;
    }
  }
  if (Object.keys(envHeaders).length > 0) provider["env_http_headers"] = envHeaders;
  return { args: [...args, ...configOverride(`model_providers.${effectiveProvider}`, provider)], env };
}

function appServerStartup(state) {
  const providerStartupConfig2 = state.providerStartupConfig ?? NO_PROVIDER_STARTUP_CONFIG;
  return { args: [...state.appServerStartupArgs ?? ["app-server"], ...providerStartupConfig2.args], env: providerStartupConfig2.env };
}

function prepareCodexHookConfig(config2) {
  if (config2?.["hooks"] === void 0) return { sessionConfig: config2, appServerStartupArgs: ["app-server"] };
  const { hooks, ...sessionConfig } = config2;
  return { sessionConfig, appServerStartupArgs: ["app-server", ...configOverride("hooks", hooks)] };
}

function startCodexConnection(codexPath, env, appServerStartupArgs = ["app-server"], options = {}) {
  const spawnEnv = env ?? process.env;
  let codex;
  if (codexPath) {
    codex = process.platform === "win32" ? (0, import_cross_spawn.default)(codexPath, appServerStartupArgs, { env: spawnEnv }) : spawn(codexPath, appServerStartupArgs, { env: spawnEnv });
  } else {
    const bundledCodexPath = require2.resolve("@openai/codex/bin/codex.js");
    codex = spawn(process.execPath, [bundledCodexPath, ...appServerStartupArgs], { env: spawnEnv });
  }
  return codex;
}

const configString = process.env["CODEX_CONFIG"];
const config = configString ? JSON.parse(configString) : undefined;
const hookConfig = prepareCodexHookConfig(config);
const startup = appServerStartup({
  appServerStartupArgs: hookConfig.appServerStartupArgs,
  providerStartupConfig: providerStartupConfig(
    process.env["MODEL_PROVIDER"] ?? null, hookConfig.sessionConfig ?? {}, null)
});
const child = startCodexConnection(process.env["CODEX_PATH"],
  {...process.env, ...startup.env}, startup.args, {disposeOnExit: false});
child.stdout.pipe(process.stdout);
child.stderr.pipe(process.stderr);
child.on("error", () => process.exit(1));
child.on("exit", code => { process.exitCode = code ?? 1; });
