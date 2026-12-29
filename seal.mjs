#!/usr/bin/env node
// Encrypt and authenticate a session's snapshot (specs/security-model.md#the-session-key).
// Usage: seal.mjs encrypt|decrypt IN OUT
// Env: CLACTION_SNAPSHOT_KEY (base64, 32 B), CLACTION_SESSION_ID, CLACTION_BASE_SHA,
//      CLACTION_SNAPSHOT_RUN_ID, CLACTION_SNAPSHOT_DIGEST (decrypt only).
// Format: "CLSNAP1\n" + 12 B IV + AES-256-GCM ciphertext + 16 B tag (AAD: session, base SHA, run id).
// Exit status: 0 done; 4 refused (wrong digest/tag); 2 usage; 1 error.
import { createCipheriv, createDecipheriv, createHash, randomBytes, timingSafeEqual } from "node:crypto";
import { closeSync, createReadStream, createWriteStream, openSync, readSync, renameSync, rmSync, statSync } from "node:fs";
import { Transform } from "node:stream";
import { pipeline } from "node:stream/promises";

const MAGIC = Buffer.from("CLSNAP1\n");
const IV_BYTES = 12;
const TAG_BYTES = 16;

class Refused extends Error {}

function fail(status, message) {
  process.stderr.write(`[claction] seal: ${message}\n`);
  process.exit(status);
}

function env(name) {
  const v = process.env[name];
  if (!v) fail(2, `${name} is required`);
  return v;
}

function sessionKey() {
  const key = Buffer.from(env("CLACTION_SNAPSHOT_KEY"), "base64");
  if (key.length !== 32) fail(2, "CLACTION_SNAPSHOT_KEY must be 32 bytes, base64");
  const session = env("CLACTION_SESSION_ID");
  const run = env("CLACTION_SNAPSHOT_RUN_ID");
  if (!/^\d+$/.test(run)) fail(2, "CLACTION_SNAPSHOT_RUN_ID must be a run id");
  const aad = Buffer.from(["claction-snapshot-v1", session, env("CLACTION_BASE_SHA"), run].join("\0"));
  return { key, aad };
}

/** Passes bytes through, hashing them. */
function hashing(hash) {
  return new Transform({
    transform(chunk, _enc, done) {
      hash.update(chunk);
      done(null, chunk);
    },
  });
}

async function encrypt(input, output) {
  const { key, aad } = sessionKey();
  const iv = randomBytes(IV_BYTES);
  const cipher = createCipheriv("aes-256-gcm", key, iv).setAAD(aad);
  const hash = createHash("sha256");
  const tmp = `${output}.tmp`;
  const out = createWriteStream(tmp, { mode: 0o600 });
  const head = Buffer.concat([MAGIC, iv]);
  hash.update(head);
  out.write(head);
  await pipeline(createReadStream(input), cipher, hashing(hash), out, { end: false });
  const tag = cipher.getAuthTag();
  hash.update(tag);
  await new Promise((resolve, reject) => out.end(tag, (err) => (err ? reject(err) : resolve())));
  renameSync(tmp, output);
  process.stdout.write(`${hash.digest("hex")}\n`);
}

async function decrypt(input, output) {
  const { key, aad } = sessionKey();
  const expected = env("CLACTION_SNAPSHOT_DIGEST");
  if (!/^[0-9a-f]{64}$/.test(expected)) fail(2, "CLACTION_SNAPSHOT_DIGEST must be a SHA-256 in hex");

  // The digest first: it is what Claction recorded when the save step reported this snapshot.
  const hash = createHash("sha256");
  await pipeline(createReadStream(input), hashing(hash), async function* (source) {
    for await (const _ of source);
  });
  if (!timingSafeEqual(hash.digest(), Buffer.from(expected, "hex"))) throw new Refused("not the snapshot Claction recorded (digest differs)");

  const size = statSync(input).size;
  if (size < MAGIC.length + IV_BYTES + TAG_BYTES) throw new Refused("too short to be a snapshot");
  const fd = openSync(input, "r");
  const head = Buffer.alloc(MAGIC.length + IV_BYTES);
  const tag = Buffer.alloc(TAG_BYTES);
  readSync(fd, head, 0, head.length, 0);
  readSync(fd, tag, 0, TAG_BYTES, size - TAG_BYTES);
  closeSync(fd);
  if (!head.subarray(0, MAGIC.length).equals(MAGIC)) throw new Refused("not a snapshot (unknown format)");
  const iv = head.subarray(MAGIC.length);

  const decipher = createDecipheriv("aes-256-gcm", key, iv).setAAD(aad).setAuthTag(tag);
  const tmp = `${output}.tmp`;
  try {
    // Plaintext goes to a temporary file nobody reads until the tag has checked out (at the end).
    await pipeline(createReadStream(input, { start: head.length, end: size - TAG_BYTES - 1 }), decipher, createWriteStream(tmp, { mode: 0o600 }));
  } catch (err) {
    rmSync(tmp, { force: true });
    if (err instanceof Error && /unable to authenticate|auth/i.test(err.message)) throw new Refused("its tag doesn't check out (wrong key, session, commit or run, or tampered with)");
    throw err;
  }
  renameSync(tmp, output);
}

const [mode, input, output] = process.argv.slice(2);
if (!["encrypt", "decrypt"].includes(mode) || !input || !output) fail(2, "usage: seal.mjs encrypt|decrypt IN OUT");
try {
  await (mode === "encrypt" ? encrypt(input, output) : decrypt(input, output));
} catch (err) {
  if (err instanceof Refused) fail(4, `refused: ${err.message}`);
  fail(1, err instanceof Error ? err.message : String(err));
}
