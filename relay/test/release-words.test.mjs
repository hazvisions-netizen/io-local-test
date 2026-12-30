import assert from "node:assert/strict";
import { after, test } from "node:test";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { buildsIn, expandLog, wordsIn } from "../glasses-log.mjs";
import { RELEASES, RELEASE_KEYS, releaseWords, webFile } from "../release-words.mjs";

const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "release-words-test-"));
after(() => fs.rmSync(scratch, { recursive: true, force: true }));

const { publicKey, privateKey } = crypto.generateKeyPairSync("ed25519");
const KEYS = [publicKey.export({ format: "der", type: "spki" }).subarray(12).toString("base64")];
const coded = (id, at, body) => {
  let sum = 0;
  for (const byte of Buffer.from(at + body)) sum = (sum * 31 + byte) & 0xffff;
  return `~${id}${at}${body}${sum.toString(16).padStart(4, "0")}\n`;
};
const start = (version) => `[SAFETY] os=${version} | mpu=true (12 regs)\n`;

/// Releases on a made-up GitHub, oldest first: [version, six letters].
function github(releases) {
  const files = new Map(), asked = [];
  releases.forEach(([version, id], at) => {
    const words = Buffer.from(JSON.stringify({ id, version, lines: { "0006": [`${id} says `, ""] } }));
    const text = Buffer.from(JSON.stringify({
      format: 1, version, earlier: releases.slice(0, at).map(([v]) => v).reverse(),
      log_words: { id, size: words.length, sha256: crypto.createHash("sha256").update(words).digest("hex") },
    }));
    const folder = `${RELEASES}/download/${version.replace(" ", "-")}`;
    files.set(`${folder}/release.json`, text).set(`${folder}/release.json.sig`, crypto.sign(null, text, privateKey)).set(`${folder}/log-words.json`, words);
    files.set(`${RELEASES}/latest/download/release.json`, text);
  });
  return { files, asked, file: async (url) => { asked.push(url.slice(RELEASES.length)); return files.get(url) ?? null; } };
}

let folders = 0;
function relay(hub, more = {}) {
  const to = path.join(scratch, `kept${folders++}`), known = wordsIn([to]);
  return { to, known, learn: releaseWords({ to, known, keys: KEYS, file: hub.file, ...more }) };
}

const OLD = "io-local 261227.0900", MID = "io-local 261228.1000", NEW = "io-local 261229.2155";

test("the words of a release's build are fetched once, kept, and make its log readable", async () => {
  const hub = github([[OLD, "aaaaa2"], [NEW, "bbbbb2"]]), { to, known, learn } = relay(hub);
  const log = start(NEW) + coded("bbbbb2", "0006", "7");
  assert.deepEqual(await learn(Buffer.from(log)), ["bbbbb2"]);
  assert.deepEqual(hub.asked, ["release.json", "release.json.sig", "log-words.json"].map((name) => `/download/io-local-261229.2155/${name}`));
  assert.equal(expandLog(Buffer.from(log), known).toString(), start(NEW) + "bbbbb2 says 7\n");
  assert.deepEqual(fs.readdirSync(to), ["bbbbb2.json"]);
  // Known now: GitHub is not asked again. Nor for a log without codes.
  assert.deepEqual(await learn(Buffer.from(log + "[LAST] plain\n")), []);
  assert.equal(hub.asked.length, 3);
});

test("a log that does not say its version is looked for in the newest release and the ones before", async () => {
  const hub = github([[OLD, "aaaaa2"], [MID, "ccccc2"], [NEW, "bbbbb2"]]), { learn } = relay(hub);
  assert.deepEqual(await learn(coded("aaaaa2", "0006", "7")), ["aaaaa2"]);
  assert.equal(hub.asked[0], "/latest/download/release.json");
  assert.equal(hub.asked.at(-1), "/download/io-local-261227.0900/log-words.json");
});

test("a build that is in no release is asked for once in a while, not with every log", async () => {
  let time = 1e12;
  const hub = github([[NEW, "bbbbb2"]]), { learn, to } = relay(hub, { now: () => time });
  const log = start("io-local 261229.2300") + coded("zzzzz2", "0006", "7");
  assert.deepEqual(await learn(log), []);
  const asked = hub.asked.length;
  time += 3600_000;
  await learn(log);
  assert.equal(hub.asked.length, asked);
  time += 6 * 3600_000;
  await learn(log);
  assert.equal(hub.asked.length, 2 * asked);
  assert.equal(fs.existsSync(to), false);
});

test("nothing is kept that the project did not sign", async (t) => {
  t.mock.method(console, "error", () => {});
  const at = (name) => `${RELEASES}/download/io-local-261229.2155/${name}`, log = start(NEW) + coded("bbbbb2", "0006", "7");
  const other = crypto.generateKeyPairSync("ed25519").privateKey;
  const changes = {
    "words that were changed": (files) => files.set(at("log-words.json"), Buffer.from(files.get(at("log-words.json")).toString().replace("says", "SAYS"))),
    "words that are not there": (files) => files.delete(at("log-words.json")),
    "a description that was changed": (files) => files.set(at("release.json"), Buffer.concat([files.get(at("release.json")), Buffer.from(" ")])),
    "another key's signature": (files) => files.set(at("release.json.sig"), crypto.sign(null, files.get(at("release.json")), other)),
    "no signature": (files) => files.delete(at("release.json.sig")),
    "another release under this name": (files) => { for (const name of ["release.json", "release.json.sig"]) files.set(at(name), files.get(at(name).replace("261229.2155", "261227.0900"))); },
  };
  for (const [what, change] of Object.entries(changes)) {
    const hub = github([[OLD, "aaaaa2"], [NEW, "bbbbb2"]]), { learn, to } = relay(hub);
    change(hub.files);
    assert.deepEqual(await learn(log), [], what);
    assert.equal(fs.existsSync(to), false, what);
  }
  // GitHub away: said, soon tried again, and the log is not held up by it.
  let time = 1e12, tries = 0;
  const { learn } = relay({ file: async () => { tries += 1; throw new Error("no network"); } }, { now: () => time });
  assert.deepEqual(await learn(log), []);
  await learn(log);
  assert.equal(tries, 1);
  time += 11 * 60_000;
  await learn(log);
  assert.equal(tries, 2);
});

test("builds are read only from whole lines, and versions only from the firmware's own line", () => {
  const damaged = coded("ccccc2", "0006", "7").replace("7", "8");
  const log = start(OLD) + coded("aaaaa2", "0006", "7") + damaged + "os=io-local 261299.0000 \n" + start("io-local ../../x") + start(NEW) + coded("aaaaa2", "0006", "1");
  assert.deepEqual(buildsIn(log), { ids: ["aaaaa2"], versions: [NEW, OLD] });
});

test("only GitHub is asked, over https, and a long file is not read to its end", async () => {
  const asked = [];
  const answers = { "https://github.com/a": [302, "", "https://release-assets.githubusercontent.com/b"], "https://release-assets.githubusercontent.com/b": [200, "words"],
    "https://github.com/away": [302, "", "https://example.com/x"], "https://github.com/plain": [302, "", "http://github.com/a"], "https://github.com/none": [404, ""], "https://github.com/bad": [500, ""] };
  const ask = async (url, options) => {
    asked.push(url);
    assert.deepEqual([options.redirect, options.headers], ["manual", { "user-agent": "glasses-relay" }]);
    const [status, body, location] = answers[url];
    return new Response(body, { status, headers: location ? { location } : {} });
  };
  assert.equal((await webFile("https://github.com/a", 5, undefined, ask)).toString(), "words");
  assert.equal(await webFile("https://github.com/none", 5, undefined, ask), null);
  await assert.rejects(webFile("https://github.com/a", 4, undefined, ask), /too long/);
  await assert.rejects(webFile("https://github.com/bad", 5, undefined, ask), /500/);
  await assert.rejects(webFile("https://github.com/away", 5, undefined, ask), /not a place of releases/);
  await assert.rejects(webFile("https://github.com/plain", 5, undefined, ask), /not a place of releases/);
  assert.ok(!asked.some((url) => url.includes("example.com") || url.startsWith("http:")));
});

test("the relay checks releases with the same keys and place as Lens", () => {
  const swift = fs.readFileSync(path.join(import.meta.dirname, "../../ios/Lens/OnPhone/Install/PublishedRelease.swift"), "utf8");
  assert.deepEqual([.../static let all: \[String\] = \[(.*)\]/.exec(swift)[1].matchAll(/"([^"]+)"/g)].map((found) => found[1]), RELEASE_KEYS);
  assert.ok(swift.includes(`"${RELEASES}"`));
});
