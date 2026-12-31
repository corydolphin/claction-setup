// Sandbox cloud identity helper (specs/cloud-identity.md, "4. Inside the sandbox").
//
// Internal helper invoked by claction-session cloud (cloud.sh), job.sh, golden builds, Google's ADC
// external_account executable mechanism, and docker-credential-claction:
//   wire-ambient <dir>      fetch available roles, wire ambient ADC/Docker config + <dir>/env + <dir>/summary.json
//   wire-role <dir> <role>  wire one role's ADC/Docker config + <dir>/env (for claction-session cloud run)
//   adc-credential <role>   print AIP-4117 executable credential JSON for Google Cloud auth libraries
//   docker-helper <op>      Docker credential helper protocol (get | list): direct OIDC -> GCP STS -> IAM exchange
//
// Claction never touches GCP access tokens: this helper exchanges Claction's 5-minute OIDC JWT
// directly with sts.googleapis.com and iamcredentials.googleapis.com inside the sandbox.

import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const SELF = fileURLToPath(import.meta.url);
const STS_URL = process.env.CLACTION_GCP_STS_URL || "https://sts.googleapis.com/v1/token";
const IAM_BASE = (process.env.CLACTION_GCP_IAM_URL || "https://iamcredentials.googleapis.com/v1").replace(/\/+$/, "");

function requiredEnv(name) {
  const value = process.env[name]?.trim();
  if (!value) throw new Error(`${name} is required`);
  return value;
}

function bearerToken() {
  const file = requiredEnv("CLACTION_CLOUD_TOKEN_FILE");
  const token = readFileSync(file, "utf8").trim();
  if (!token) throw new Error(`empty token file: ${file}`);
  return token;
}

async function askClaction(body, { retries = 1 } = {}) {
  const origin = requiredEnv("CLACTION_ORIGIN").replace(/\/+$/, "");
  const token = bearerToken();
  let lastError = "could not reach Claction";
  for (let attempt = 1; attempt <= retries; attempt++) {
    if (attempt > 1) await new Promise((r) => setTimeout(r, Number(process.env.CLACTION_CLOUD_RETRY_MS || 1500)));
    let res;
    try {
      res = await fetch(`${origin}/runner/cloud-identity`, {
        method: "POST",
        headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
        body: JSON.stringify(body),
        signal: AbortSignal.timeout(15_000),
      });
    } catch (err) {
      lastError = `could not reach Claction: ${err instanceof Error ? err.message : String(err)}`;
      continue;
    }
    const data = await res.json().catch(() => null);
    if (res.ok && data && typeof data === "object") return data;
    const msg = typeof data?.error === "string" ? data.error : `Claction answered HTTP ${res.status}`;
    if (res.status === 429 || res.status >= 500) {
      lastError = msg;
      continue;
    }
    throw new Error(msg);
  }
  throw new Error(lastError);
}

function shellQuote(s) {
  return `'${s.replace(/'/g, `'\\''`)}'`;
}

function writePrivateFile(path, content, mode = 0o600) {
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  writeFileSync(path, content, { mode });
  chmodSync(path, mode);
}

const RESERVED_TOKEN_ENV = new Set([
  "PATH",
  "HOME",
  "SHELL",
  "USER",
  "LOGNAME",
  "TERM",
  "IFS",
  "BASH_ENV",
  "ENV",
  "LD_PRELOAD",
  "LD_LIBRARY_PATH",
  "NODE_OPTIONS",
  "PYTHONPATH",
  "RUBYOPT",
  "PERL5OPT",
  "JAVA_TOOL_OPTIONS",
  "GIT_SSH_COMMAND",
  "GOOGLE_APPLICATION_CREDENTIALS",
  "CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE",
  "GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES",
  "DOCKER_CONFIG",
]);

function validateTokenEnv(name) {
  if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(name) || RESERVED_TOKEN_ENV.has(name) || name.startsWith("CLACTION_")) {
    throw new Error(`refused --token-env name: ${name}`);
  }
}

/** Write Google ADC external_account JSON, executable wrapper, optional Docker credHelpers, and NUL-delimited env file. */
function writeRoleFiles(dir, role, extraEnv = []) {
  const absDir = resolve(dir);
  mkdirSync(absDir, { recursive: true, mode: 0o700 });
  chmodSync(absDir, 0o700);

  const origin = requiredEnv("CLACTION_ORIGIN").replace(/\/+$/, "");
  const tokenFile = resolve(requiredEnv("CLACTION_CLOUD_TOKEN_FILE"));
  const adcExec = join(absDir, "adc-exec.sh");
  writePrivateFile(
    adcExec,
    `#!/usr/bin/env bash\nset -euo pipefail\nCLACTION_ORIGIN=${shellQuote(origin)} CLACTION_CLOUD_TOKEN_FILE=${shellQuote(tokenFile)} exec ${shellQuote(process.execPath)} ${shellQuote(SELF)} adc-credential ${shellQuote(role.name)}\n`,
    0o700,
  );

  const config = role.config;
  const adcPath = join(absDir, "adc.json");
  const adc = {
    universe_domain: "googleapis.com",
    type: "external_account",
    audience: `//iam.googleapis.com/${config.workloadIdentityProvider}`,
    subject_token_type: "urn:ietf:params:oauth:token-type:jwt",
    token_url: STS_URL,
    service_account_impersonation_url: `${IAM_BASE}/projects/-/serviceAccounts/${encodeURIComponent(config.serviceAccount)}:generateAccessToken`,
    credential_source: {
      executable: {
        command: adcExec,
        timeout_millis: 30_000,
      },
    },
  };
  writePrivateFile(adcPath, `${JSON.stringify(adc, null, 2)}\n`, 0o600);

  const envEntries = [
    ["GOOGLE_APPLICATION_CREDENTIALS", adcPath],
    ["CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE", adcPath],
    ["GOOGLE_EXTERNAL_ACCOUNT_ALLOW_EXECUTABLES", "1"],
  ];

  const registries = Array.isArray(config.registries) ? config.registries : [];
  if (registries.length > 0) {
    const regMap = Object.fromEntries(registries.map((h) => [h, role.name]));
    const regFile = join(absDir, "registries.json");
    writePrivateFile(regFile, `${JSON.stringify(regMap, null, 2)}\n`, 0o600);

    // Build a private DOCKER_CONFIG merging any existing non-conflicting config from $HOME/.docker/config.json.
    const dockerDir = join(absDir, "docker");
    mkdirSync(dockerDir, { recursive: true, mode: 0o700 });
    let baseDocker = {};
    const existingDocker = process.env.DOCKER_CONFIG ? join(process.env.DOCKER_CONFIG, "config.json") : join(process.env.HOME || "", ".docker", "config.json");
    if (existingDocker && existsSync(existingDocker)) {
      try {
        const parsed = JSON.parse(readFileSync(existingDocker, "utf8"));
        if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) baseDocker = parsed;
      } catch {}
    }
    const credHelpers = { ...(baseDocker.credHelpers && typeof baseDocker.credHelpers === "object" ? baseDocker.credHelpers : {}) };
    for (const host of registries) credHelpers[host] = "claction";
    writePrivateFile(join(dockerDir, "config.json"), `${JSON.stringify({ ...baseDocker, credHelpers }, null, 2)}\n`, 0o600);

    envEntries.push(["DOCKER_CONFIG", dockerDir]);
    envEntries.push(["CLACTION_CLOUD_REGISTRIES_FILE", regFile]);
  }

  for (const [k, v] of extraEnv) envEntries.push([k, v]);

  writePrivateFile(join(absDir, "env"), envEntries.map(([k, v]) => `${k}=${v}\0`).join(""), 0o600);
}

/** Direct sandbox-to-GCP exchange: Claction OIDC JWT -> GCP STS -> IAM Credentials generateAccessToken. */
async function exchangeForGcpAccessToken(roleName) {
  const minted = await askClaction({ action: "token", role: roleName });
  const jwt = minted.token;
  const config = minted.role?.config;
  if (!jwt || !config?.workloadIdentityProvider || !config?.serviceAccount) {
    throw new Error("Claction returned an incomplete cloud identity response");
  }

  const stsRes = await fetch(STS_URL, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      grant_type: "urn:ietf:params:oauth:grant-type:token-exchange",
      audience: `//iam.googleapis.com/${config.workloadIdentityProvider}`,
      scope: "https://www.googleapis.com/auth/cloud-platform",
      requested_token_type: "urn:ietf:params:oauth:token-type:access_token",
      subject_token: jwt,
      subject_token_type: "urn:ietf:params:oauth:token-type:jwt",
    }),
    signal: AbortSignal.timeout(15_000),
  });
  const stsBody = await stsRes.json().catch(() => null);
  if (!stsRes.ok || typeof stsBody?.access_token !== "string") {
    const detail = stsBody?.error_description || stsBody?.error || `HTTP ${stsRes.status}`;
    throw new Error(`GCP STS token exchange failed: ${detail}`);
  }

  const scopes = Array.isArray(config.scopes) && config.scopes.length > 0 ? config.scopes : ["https://www.googleapis.com/auth/cloud-platform"];
  const iamRes = await fetch(`${IAM_BASE}/projects/-/serviceAccounts/${encodeURIComponent(config.serviceAccount)}:generateAccessToken`, {
    method: "POST",
    headers: { Authorization: `Bearer ${stsBody.access_token}`, "Content-Type": "application/json" },
    body: JSON.stringify({ scope: scopes, lifetime: "3600s" }),
    signal: AbortSignal.timeout(15_000),
  });
  const iamBody = await iamRes.json().catch(() => null);
  if (!iamRes.ok || typeof iamBody?.accessToken !== "string") {
    const detail = iamBody?.error?.message || `HTTP ${iamRes.status}`;
    throw new Error(`GCP service account impersonation failed: ${detail}`);
  }
  return { accessToken: iamBody.accessToken, expireTime: iamBody.expireTime ?? null, role: minted.role };
}

function readRegistryMap() {
  const file = process.env.CLACTION_CLOUD_REGISTRIES_FILE;
  if (!file || !existsSync(file)) return {};
  try {
    const parsed = JSON.parse(readFileSync(file, "utf8"));
    return parsed && typeof parsed === "object" ? parsed : {};
  } catch {
    return {};
  }
}

function normalizeHost(raw) {
  const trimmed = raw.trim();
  if (!trimmed) return "";
  try {
    if (trimmed.includes("://")) return new URL(trimmed).host.toLowerCase();
  } catch {}
  return trimmed.split("/")[0].toLowerCase();
}

async function main() {
  const [cmd, ...args] = process.argv.slice(2);
  switch (cmd) {
    case "wire-ambient": {
      const [dir] = args;
      if (!dir) throw new Error("usage: cloud-gcp.mjs wire-ambient <dir>");
      const reply = await askClaction({ action: "ls" }, { retries: 3 });
      const roles = Array.isArray(reply.roles) ? reply.roles : [];
      const ambientConflict = Array.isArray(reply.ambient_conflict) ? reply.ambient_conflict : [];
      const ambientGcp = roles.filter((r) => r.provider === "gcp_wif" && r.load === "start");
      const ambientRole = ambientConflict.length === 0 && ambientGcp.length === 1 ? ambientGcp[0] : null;
      const absDir = resolve(dir);
      mkdirSync(absDir, { recursive: true, mode: 0o700 });
      chmodSync(absDir, 0o700);
      if (ambientRole) {
        writeRoleFiles(absDir, ambientRole);
      } else {
        writePrivateFile(join(absDir, "env"), "", 0o600);
      }
      writePrivateFile(
        join(absDir, "summary.json"),
        `${JSON.stringify({ roles: roles.map((r) => ({ name: r.name, provider: r.provider, load: r.load })), ambientRole: ambientRole?.name ?? null, ambientConflict })}\n`,
        0o600,
      );
      return;
    }
    case "wire-role": {
      const [dir, roleName, ...rest] = args;
      if (!dir || !roleName) throw new Error("usage: cloud-gcp.mjs wire-role <dir> <role> [--token-env <var>]");
      let tokenEnv = "";
      if (rest.length === 2 && rest[0] === "--token-env" && rest[1]) {
        tokenEnv = rest[1];
        validateTokenEnv(tokenEnv);
      } else if (rest.length > 0) {
        throw new Error("usage: cloud-gcp.mjs wire-role <dir> <role> [--token-env <var>]");
      }
      if (tokenEnv) {
        const { accessToken, role } = await exchangeForGcpAccessToken(roleName);
        writeRoleFiles(dir, role, [[tokenEnv, accessToken]]);
        return;
      }
      const reply = await askClaction({ action: "ls" });
      const role = (reply.roles || []).find((r) => r.name === roleName);
      if (!role) throw new Error(`cloud role ${roleName} is not available in this sandbox`);
      writeRoleFiles(dir, role);
      return;
    }
    case "adc-credential": {
      const [roleName] = args;
      if (!roleName) throw new Error("usage: cloud-gcp.mjs adc-credential <role>");
      try {
        const minted = await askClaction({ action: "token", role: roleName });
        process.stdout.write(
          `${JSON.stringify({
            version: 1,
            success: true,
            token_type: "urn:ietf:params:oauth:token-type:jwt",
            id_token: minted.token,
            expiration_time: minted.expires_at,
          })}\n`,
        );
      } catch (err) {
        // AIP-4117: exit 0 with {version: 1, success: false, code, message} so Google auth libraries
        // parse the JSON and surface Claction's refusal reason instead of discarding stdout on exit != 0.
        process.stdout.write(
          `${JSON.stringify({
            version: 1,
            success: false,
            code: "1",
            message: err instanceof Error ? err.message : String(err),
          })}\n`,
        );
      }
      return;
    }
    case "docker-helper": {
      const [op] = args;
      const regMap = readRegistryMap();
      if (op === "list") {
        const out = Object.fromEntries(Object.keys(regMap).map((h) => [h, "oauth2accesstoken"]));
        process.stdout.write(`${JSON.stringify(out)}\n`);
        return;
      }
      if (op !== "get") throw new Error("docker-credential-claction supports only 'get' and 'list'");
      const stdin = readFileSync(0, "utf8");
      const host = normalizeHost(stdin);
      const roleName = process.env.CLACTION_CLOUD_ROLE || regMap[host];
      if (!roleName) throw new Error(`no Claction cloud role is configured for registry ${host || "(empty)"}`);
      const { accessToken } = await exchangeForGcpAccessToken(roleName);
      process.stdout.write(`${JSON.stringify({ ServerURL: host, Username: "oauth2accesstoken", Secret: accessToken })}\n`);
      return;
    }
    default:
      throw new Error("usage: cloud-gcp.mjs wire-ambient | wire-role | adc-credential | docker-helper");
  }
}

main().catch((err) => {
  process.stderr.write(`claction-session cloud: ${err instanceof Error ? err.message : String(err)}\n`);
  process.exit(1);
});
