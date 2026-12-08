#!/usr/bin/env node
// Check a snapshot archive before snapshot.sh extracts it: the restore allow-lists of
// specs/06-security-model.md ("The session key", guarantee 7), as a second layer under the
// encryption. It reads the tar headers itself, so it behaves the same with GNU tar (runners) and
// bsdtar (macOS), and never trusts how either prints names.
//
//   tar-check.mjs ARCHIVE [--only A,B,...] [--never A,B,...] [--no-symlinks] [--no-dot-git]
//
// Every archive: no absolute path, no `..`, nothing but files, folders and symbolic links (no hard
// links or devices), and nothing written through a symbolic link the archive itself creates.
//   --only        every member's first path component is one of these (a trailing * is a prefix)
//   --never       no member's first path component is one of these
//   --no-symlinks no symbolic links at all
//   --no-dot-git  no path component is `.git`
// An empty file is an empty archive (snapshot.sh writes one when there is nothing to save).
//
// Exit status: 0 fine; 4 refused (says which member and why); 2 bad usage; 1 unreadable.
import { closeSync, fstatSync, openSync, readSync } from "node:fs";

const BLOCK = 512;

function fail(status, message) {
  process.stderr.write(`[claction] snapshot: ${message}\n`);
  process.exit(status);
}

const args = process.argv.slice(2);
const archive = args.shift();
if (!archive) fail(2, "usage: tar-check.mjs ARCHIVE [--only A,B] [--never A,B] [--no-symlinks] [--no-dot-git]");
const opts = { only: null, never: [], noSymlinks: false, noDotGit: false };
while (args.length) {
  const a = args.shift();
  if (a === "--only") opts.only = list(args.shift());
  else if (a === "--never") opts.never = list(args.shift());
  else if (a === "--no-symlinks") opts.noSymlinks = true;
  else if (a === "--no-dot-git") opts.noDotGit = true;
  else fail(2, `unknown option ${a}`);
}

function list(v) {
  if (v === undefined) fail(2, "an option is missing its list");
  return v.split(",").map((s) => s.replace(/^\.\//, "")).filter(Boolean);
}

function matches(patterns, name) {
  return patterns.some((p) => (p.endsWith("*") ? name.startsWith(p.slice(0, -1)) : name === p));
}

function cstring(buf, start, len) {
  const s = buf.subarray(start, start + len);
  const end = s.indexOf(0);
  return s.subarray(0, end === -1 ? s.length : end).toString("utf8");
}

function octal(buf, start, len) {
  if (buf[start] & 0x80) {
    // base-256, for sizes over 8 GiB
    let n = 0;
    for (let i = start + 1; i < start + len; i++) n = n * 256 + buf[i];
    return n;
  }
  const s = cstring(buf, start, len).trim();
  return s ? parseInt(s, 8) : 0;
}

/** pax records: "<len> key=value\n" */
function pax(data) {
  const out = {};
  let i = 0;
  while (i < data.length) {
    const sp = data.indexOf(0x20, i);
    if (sp === -1) break;
    const len = parseInt(data.subarray(i, sp).toString(), 10);
    if (!len) break;
    const rec = data.subarray(sp + 1, i + len - 1).toString("utf8");
    const eq = rec.indexOf("=");
    if (eq > 0) out[rec.slice(0, eq)] = rec.slice(eq + 1);
    i += len;
  }
  return out;
}

class Refused extends Error {}

function check(name, type, link, symlinks) {
  if (name.startsWith("/")) throw new Refused(`${name}: an absolute path`);
  const clean = name.replace(/^(\.\/)+/, "").replace(/\/+$/, "");
  if (clean === "" || clean === ".") return; // the archive's root folder
  const parts = clean.split("/").filter((p) => p !== "" && p !== ".");
  if (parts.includes("..")) throw new Refused(`${name}: goes up a folder (..)`);
  if (opts.noDotGit && parts.includes(".git")) throw new Refused(`${name}: inside a .git folder`);
  const top = parts[0];
  if (opts.only && !matches(opts.only, top)) throw new Refused(`${name}: not something a snapshot saves here`);
  if (matches(opts.never, top)) throw new Refused(`${name}: the runner's own, never restored`);
  for (let i = 1; i < parts.length; i++) {
    if (symlinks.has(parts.slice(0, i).join("/"))) throw new Refused(`${name}: written through the symbolic link ${parts.slice(0, i).join("/")}`);
  }
  const path = parts.join("/");
  if (type === "2") {
    if (opts.noSymlinks) throw new Refused(`${name}: a symbolic link (to ${link})`);
    symlinks.add(path);
  } else if (!["0", "\0", "", "5", "7"].includes(type)) {
    throw new Refused(`${name}: ${type === "1" ? "a hard link" : `an entry of type ${JSON.stringify(type)}`}`);
  } else {
    symlinks.delete(path); // replaced by a file or folder
  }
}

function walk(fd, size) {
  const head = Buffer.alloc(BLOCK);
  const symlinks = new Set();
  let pos = 0;
  let longName = null;
  let longLink = null;
  let ext = {};
  const read = (n, at) => {
    const b = Buffer.alloc(n);
    if (readSync(fd, b, 0, n, at) !== n) throw new Error("truncated archive");
    return b;
  };
  while (pos + BLOCK <= size) {
    if (readSync(fd, head, 0, BLOCK, pos) !== BLOCK) throw new Error("truncated archive");
    if (head.every((b) => b === 0)) return; // end of archive
    const type = String.fromCharCode(head[156]);
    const len = octal(head, 124, 12);
    const dataAt = pos + BLOCK;
    pos = dataAt + Math.ceil(len / BLOCK) * BLOCK;
    if (type === "L" || type === "K" || type === "x") {
      if (len > 1 << 20) throw new Refused("a header over 1 MiB");
      const data = read(len, dataAt);
      if (type === "L") longName = cstring(data, 0, data.length);
      else if (type === "K") longLink = cstring(data, 0, data.length);
      else ext = pax(data);
      continue;
    }
    if (type === "g") continue; // global pax header: nothing we read
    let name = cstring(head, 0, 100);
    const magic = head.subarray(257, 263).toString("latin1");
    if (magic === "ustar\0") {
      const prefix = cstring(head, 345, 155);
      if (prefix) name = `${prefix}/${name}`;
    }
    name = ext.path ?? longName ?? name;
    const link = ext.linkpath ?? longLink ?? cstring(head, 157, 100);
    longName = longLink = null;
    ext = {};
    check(name, type, link, symlinks);
  }
}

let fd;
try {
  fd = openSync(archive, "r");
} catch (err) {
  fail(1, `can't read ${archive}: ${err instanceof Error ? err.message : err}`);
}
try {
  walk(fd, fstatSync(fd).size);
} catch (err) {
  if (err instanceof Refused) fail(4, `refused: ${archive.split("/").slice(-2).join("/")} holds ${err.message}`);
  fail(1, `can't read ${archive}: ${err instanceof Error ? err.message : err}`);
} finally {
  closeSync(fd);
}
