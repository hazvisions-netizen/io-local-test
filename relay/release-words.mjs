// The words of the glasses' log for firmware that was not built on this machine. A release of
// io-local on GitHub has them as a file of its own, log-words.json, named with its hash in the
// signed description release.json (io-local/tools/make_release.py). When a log comes in from a build
// whose words are not here, they are fetched once and kept beside the others (glasses-log.mjs).
//
// GitHub is sent nothing but plain requests for public files: no part of the log and no name.
// Nothing fetched is used before the signature and the hash are found good. If anything fails, the
// log is kept as codes, as before.
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { buildsIn, isWords } from "./glasses-log.mjs";

/// The public keys of the project's releases, the same as in Lens (ReleaseKeys in PublishedRelease.swift).
export const RELEASE_KEYS = ["ehrzevvOCXxVo0FEMG3FTiGmiGXNy63mFSjTCQyRB+Y="];
export const RELEASES = "https://github.com/nelssec/io-local/releases";
/// GitHub itself, and where it keeps the files of releases.
const HOSTS = new Set(["github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"]);
const VERSION = /^io-local \d{6}\.\d{4}$/;
/// A build that was not found is not looked for again before this.
const AGAIN_MS = 6 * 3600_000;
/// Nor before this, when GitHub could not be asked or sent something wrong.
const AFTER_FAULT_MS = 10 * 60_000;
const WITHIN_MS = 15_000;
const DESCRIPTION_MOST = 128 << 10, WORDS_MOST = 1 << 20;

const tag = (version) => version.replace(" ", "-");

/// A public file, whole and no longer than `most`, or null when there is none.
export async function webFile(url, most, signal, ask = fetch) {
  for (let hops = 0; hops < 5; hops++) {
    const at = new URL(url);
    if (at.protocol !== "https:" || !HOSTS.has(at.hostname)) throw new Error(`not a place of releases: ${at.hostname}`);
    const reply = await ask(url, { redirect: "manual", signal, headers: { "user-agent": "glasses-relay" } });
    if (reply.status >= 300 && reply.status < 400 && reply.headers.get("location")) {
      await reply.body?.cancel();
      url = new URL(reply.headers.get("location"), url).href;
      continue;
    }
    if (reply.status === 404) { await reply.body?.cancel(); return null; }
    if (!reply.ok) throw new Error(`GitHub answered ${reply.status}`);
    const parts = [];
    let size = 0;
    for await (const part of reply.body) {
      size += part.length;
      if (size > most) throw new Error("the file is too long");
      parts.push(part);
    }
    return Buffer.concat(parts);
  }
  throw new Error("sent on too often");
}

function signed(text, signature, keys) {
  return signature.length === 64 && keys.some((key) => {
    const der = Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(key, "base64")]);
    return der.length === 44 && crypto.verify(null, text, { key: der, format: "der", type: "spki" }, signature);
  });
}

/// `learn(log)` fetches the words that a log needs and are not here, into the folder `to`.
export function releaseWords({ to, known, keys = RELEASE_KEYS, file = webFile, now = Date.now }) {
  const missed = new Map();

  async function description(version, signal) {
    // The signature of the newest is found by the version it names, as Lens does; nothing else is read before.
    const text = await file(`${RELEASES}/${version ? `download/${tag(version)}` : "latest/download"}/release.json`, DESCRIPTION_MOST, signal);
    if (!text) return null;
    const named = version ?? JSON.parse(text).version;
    if (!VERSION.test(named)) throw new Error("a release without a version");
    const signature = await file(`${RELEASES}/download/${tag(named)}/release.json.sig`, 1 << 10, signal);
    if (!signature || !signed(text, signature, keys)) throw new Error("the release is not signed by the project");
    const release = JSON.parse(text);
    if (release.version !== named) throw new Error("GitHub sent another version");
    return release;
  }

  async function wordsOf(id, versions, signal) {
    const seen = new Set();
    for (let next = [...versions, null]; next.length;) {
      const version = next.shift();
      if (version && seen.has(version)) continue;
      const release = await description(version, signal);
      if (version) seen.add(version);
      if (!release) continue;
      seen.add(release.version);
      if (version === null) next = (Array.isArray(release.earlier) ? release.earlier : []).filter((v) => VERSION.test(v)).slice(0, 10);
      const wanted = release.log_words;
      if (wanted?.id !== id) continue;
      const data = await file(`${RELEASES}/download/${tag(release.version)}/log-words.json`, WORDS_MOST, signal);
      if (!data || data.length !== wanted.size || crypto.createHash("sha256").update(data).digest("hex") !== wanted.sha256) {
        throw new Error("the words are not those of the signed release");
      }
      if (!isWords(JSON.parse(data), id)) throw new Error("the file does not hold this build's words");
      return data;
    }
    return null;
  }

  return async function learn(log) {
    const learnt = [];
    const { ids, versions } = buildsIn(log);
    const wanted = ids.filter((id) => !known(id) && !(now() - missed.get(id) < AGAIN_MS)).slice(0, 3);
    if (!wanted.length) return learnt;
    const signal = AbortSignal.timeout(WITHIN_MS);
    for (const id of wanted) {
      // Marked first, so that a second log meanwhile does not ask again.
      missed.set(id, now());
      try {
        const data = await wordsOf(id, versions, signal);
        if (!data) continue;
        fs.mkdirSync(to, { recursive: true, mode: 0o700 });
        // Whole or not at all.
        const target = path.join(to, `${id}.json`);
        fs.writeFileSync(`${target}.part`, data, { mode: 0o600 });
        fs.renameSync(`${target}.part`, target);
        missed.delete(id);
        learnt.push(id);
      } catch (error) {
        missed.set(id, now() - AGAIN_MS + AFTER_FAULT_MS);
        console.error(`words of the log of build ${id}: ${error.message}`);
      }
    }
    return learnt;
  };
}
