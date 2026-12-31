#!/usr/bin/env node
// Encode/encrypt vault login files with an optional per-user subkey (specs/vault.md#a-key-of-the-orgs-own).
// Usage: vault-seal.mjs derive USER | pack NAME PATH | unpack NAME PATH
// Env: CLACTION_VAULT_KEY (derive), CLACTION_VAULT_KEY_FILE (pack/unpack).
// Format: base64(file) or "rk1." + base64(12 B IV + AES-256-GCM ciphertext + 16 B tag; AAD: name, path).
// Exit status: 0 done; 4 bad/missing key; 2 usage; 1 error.
import { createCipheriv, createDecipheriv, hkdfSync, randomBytes } from "node:crypto";
import { existsSync, readFileSync, writeSync } from "node:fs";

const PREFIX = "rk1.";
const CONTEXT = "claction-vault-login/v1";

function fail(status, message) {
  process.stderr.write(`claction-session vault: ${message}\n`);
  process.exit(status);
}

function print(data) {
  const bytes = Buffer.from(data);
  for (let at = 0; at < bytes.length; ) at += writeSync(1, bytes, at);
}

/** The user's key, or null when this runner has none. */
function userKey() {
  const file = process.env.CLACTION_VAULT_KEY_FILE;
  const key = file && existsSync(file) ? Buffer.from(readFileSync(file, "utf8"), "base64") : Buffer.alloc(0);
  if (key.length !== 0 && key.length !== 32) fail(1, "the vault key file is damaged");
  return key.length ? key : null;
}

function pack(file, key, aad) {
  if (!key) return file.toString("base64");
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key, iv).setAAD(aad);
  return PREFIX + Buffer.concat([iv, cipher.update(file), cipher.final(), cipher.getAuthTag()]).toString("base64");
}

function unpack(text, key, aad, name) {
  if (!text.startsWith(PREFIX)) return Buffer.from(text, "base64");
  if (!key) fail(4, `${name} was encrypted with a key this runner doesn't have: the workflow must pass the vault-key it was saved with`);
  const sealed = Buffer.from(text.slice(PREFIX.length), "base64");
  try {
    const decipher = createDecipheriv("aes-256-gcm", key, sealed.subarray(0, 12), { authTagLength: 16 }).setAAD(aad).setAuthTag(sealed.subarray(-16));
    return Buffer.concat([decipher.update(sealed.subarray(12, -16)), decipher.final()]);
  } catch {
    return fail(4, `${name} doesn't open with this runner's vault-key: it was saved with another one. Sign in with the tool again and save it`);
  }
}

const [mode, name, path] = process.argv.slice(2);
if (mode === "derive" && /^\d+$/.test(name ?? "") && process.env.CLACTION_VAULT_KEY) {
  print(Buffer.from(hkdfSync("sha256", process.env.CLACTION_VAULT_KEY, name, CONTEXT, 32)).toString("base64"));
} else if ((mode === "pack" || mode === "unpack") && name && path) {
  const aad = Buffer.from([CONTEXT, name, path].join("\0"));
  const input = readFileSync(0);
  print(mode === "pack" ? pack(input, userKey(), aad) : unpack(input.toString("utf8").trim(), userKey(), aad, name));
} else {
  fail(2, "usage: vault-seal.mjs derive USER | pack NAME PATH | unpack NAME PATH");
}
