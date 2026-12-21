#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// POSIX selection excerpt from @agentclientprotocol/codex-acp 2.16.1.
// npm dist/index.js SHA-256 a9ba016bbf8fff2ff4f070bd9937d143660838f0612133dfb73793cc47291df3.
// Upstream gitHead 39db6945183e308712631e1f2ecec94f2ce4139c.
// Function bodies below are verbatim, except that startCodexConnection, which
// only adds ACP/IO plumbing around spawnCodexProcess, is replaced by that call.
// This fixture starts a distinguishable offline engine, not a provider.
import {spawn} from "node:child_process";
import {createRequire} from "node:module";
const require2 = createRequire(import.meta.url);
const NO_PROVIDER_STARTUP_CONFIG = { args: [], env: {} };
const UNBOUNDED_CONNECTION_RETRIES_FEATURE = "unbounded_connection_retries";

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

function isRecord2(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function recordOrNull(value) {
  return isRecord2(value) ? value : null;
}

function gatewayConnectionRetryFeatures(config2) {
  const features = isJsonObject4(config2["features"]) ? config2["features"] : {};
  if (UNBOUNDED_CONNECTION_RETRIES_FEATURE in features || `features.${UNBOUNDED_CONNECTION_RETRIES_FEATURE}` in config2) {
    return null;
  }
  return { [UNBOUNDED_CONNECTION_RETRIES_FEATURE]: false };
}

function boundGatewayConnectionRetries(config2) {
  const retryFeatures = gatewayConnectionRetryFeatures(config2);
  if (retryFeatures === null) return config2;
  const features = isJsonObject4(config2["features"]) ? config2["features"] : {};
  return { ...config2, features: { ...features, ...retryFeatures } };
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
    return boundGatewayConnectionRetries(newConfig);
  } else {
    return config2;
  }
}

function providerStartupConfig(modelProvider, config2, gatewayConfig) {
  const configuredProvider = typeof config2["model_provider"] === "string" ? config2["model_provider"] : null;
  const effectiveProvider = gatewayConfig?.modelProvider ?? modelProvider ?? configuredProvider;
  if (effectiveProvider === null) return NO_PROVIDER_STARTUP_CONFIG;
  const args = [
    ...configOverride("model_provider", effectiveProvider),
    ...gatewayConfig?.modelCatalog ? configOverride("model_catalog_json", gatewayConfig.modelCatalog) : []
  ];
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

function configPathParts(key, value) {
  if (!key.startsWith("projects.")) return key.split(".");
  const project = key.slice("projects.".length);
  if (project.endsWith(".trust_level") && !recordOrNull(value)) {
    return ["projects", project.slice(0, -".trust_level".length), "trust_level"];
  }
  return ["projects", project];
}

function expandConfigTables(config2, ...tables) {
  const paths = Object.keys(config2).filter((key) => tables.some((table) => key.startsWith(`${table}.`))).sort();
  if (paths.length === 0) return config2;
  const result = { ...config2 };
  for (const path19 of paths) {
    const parts = configPathParts(path19, result[path19]);
    const field = parts.pop();
    let parent = result;
    for (const part of parts) {
      const existing = parent[part];
      parent = parent[part] = Object.assign(
        /* @__PURE__ */ Object.create(null),
        existing && typeof existing === "object" && !Array.isArray(existing) ? existing : {}
      );
    }
    parent[field] = result[path19];
    delete result[path19];
  }
  return result;
}

function prepareCodexStartupConfig(config2) {
  const appServerStartupArgs = ["app-server"];
  if (!config2) return { sessionConfig: config2, appServerStartupArgs };
  const { hooks, projects, ...sessionConfig } = expandConfigTables(config2, "projects");
  if (hooks !== void 0) appServerStartupArgs.push(...configOverride("hooks", hooks));
  if (projects != null) appServerStartupArgs.push(...configOverride("projects", projects));
  return { sessionConfig, appServerStartupArgs };
}

function spawnCodexProcess(codexPath, args, env) {
  if (codexPath) {
    return process.platform === "win32" ? (0, import_cross_spawn.default)(codexPath, args, { env }) : spawn(codexPath, args, { env });
  }
  const bundledCodexPath = require2.resolve("@openai/codex/bin/codex.js");
  return spawn(process.execPath, [bundledCodexPath, ...args], { env });
}

const configString = process.env["CODEX_CONFIG"];
const config = configString ? JSON.parse(configString) : undefined;
const { sessionConfig, appServerStartupArgs } = prepareCodexStartupConfig(config);
const startup = appServerStartup({
  appServerStartupArgs,
  providerStartupConfig: providerStartupConfig(
    process.env["MODEL_PROVIDER"] ?? null, sessionConfig ?? {}, null)
});
const child = spawnCodexProcess(process.env["CODEX_PATH"],
  startup.args, {...process.env, ...startup.env});
child.stdout.pipe(process.stdout);
child.stderr.pipe(process.stderr);
child.on("error", () => process.exit(1));
child.on("exit", code => { process.exitCode = code ?? 1; });
