import assert from "node:assert/strict";
import { after, test } from "node:test";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { MOST_LINES, keepPhoneLog } from "../phone-log.mjs";

const relay = path.resolve(import.meta.dirname, "..");
const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "phone-log-test-"));
after(() => fs.rmSync(scratch, { recursive: true, force: true }));
const place = (name) => {
  const folder = path.join(scratch, name);
  fs.mkdirSync(folder);
  const file = path.join(folder, "phone-log.txt");
  return { keep: (text, journal, from) => keepPhoneLog(folder, Buffer.from(text), journal, from), read: () => fs.readFileSync(file, "utf8") };
};
const A = "00000000aaaaaaaa", B = "00000000bbbbbbbb";

test("new lines are added, and a batch sent twice is written once", () => {
  const log = place("adds");
  assert.deepEqual(log.keep("one\ntwo\n", A, "0"), { bytes: 8, next: 2 });
  assert.equal(log.keep("three\n", A, "2").next, 3);
  // The answer was lost: the same again, with a line more.
  assert.equal(log.keep("three\nfour\n", A, "2").next, 4);
  assert.equal(log.keep("three\n", A, "2").next, 4);
  assert.equal(log.read(), "one\ntwo\nthree\nfour\n");
});

test("lines that never came are said to be missing, and another journal goes on in the same file", () => {
  const log = place("gaps");
  log.keep("one\n", A, "0");
  assert.equal(log.keep("nine\n", A, "8").next, 9);
  // Lens was installed again, or iOS emptied its cache.
  assert.equal(log.keep("new\n", B, "40").next, 41);
  assert.equal(log.read(), "one\n(7 lines are missing here)\nnine\nnew\n");
});

test("a Lens that sends the whole journal replaces the file, as before", () => {
  const log = place("whole");
  log.keep("one\n", A, "0");
  assert.deepEqual(log.keep("all\nof it", null, null), { bytes: 9 });
  assert.equal(log.read(), "all\nof it");
  assert.equal(log.keep("two\n", A, "1").next, 2);
  assert.equal(log.read(), "all\nof it\ntwo\n");
});

test("the file does not grow without end, and a wrong name or number is refused", () => {
  const log = place("long");
  const lines = Array.from({ length: MOST_LINES + 10 }, (_, at) => `line ${at}`);
  assert.equal(log.keep(lines.join("\n"), A, "0").next, lines.length);
  assert.deepEqual(log.read().trimEnd().split("\n"), lines.slice(10));
  for (const [journal, from] of [["../x", "0"], ["", "0"], [A, null], [A, "-1"], [A, "1e3"]]) assert.equal(log.keep("x\n", journal, from), null);
  assert.equal(log.read().includes("x\n"), false);
});

test("the relay answers with the number to go on from", async () => {
  const data = path.join(scratch, "data");
  const port = 22000 + Math.floor(Math.random() * 1000);
  const child = spawn(process.execPath, ["server.mjs"], {
    cwd: relay, stdio: ["ignore", "pipe", "pipe"],
    env: { ...process.env, GLASSES_RELAY_PORT: String(port), GLASSES_DATA_DIR: data },
  });
  try {
    let output = "";
    child.stdout.on("data", (chunk) => { output += chunk; });
    child.stderr.on("data", (chunk) => { output += chunk; });
    const deadline = Date.now() + 10_000;
    while (!output.includes("glasses relay on")) {
      if (child.exitCode !== null || Date.now() > deadline) throw new Error(`Relay did not start: ${output}`);
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
    const send = (query, body) => fetch(`http://127.0.0.1:${port}/api/phone-log${query}`, { method: "POST", body });
    assert.deepEqual(await (await send(`?journal=${A}&from=0`, "one\n")).json(), { bytes: 4, next: 1 });
    assert.deepEqual(await (await send(`?journal=${A}&from=1`, "two\n")).json(), { bytes: 4, next: 2 });
    assert.equal((await send(`?journal=x&from=1`, "two\n")).status, 400);
    assert.equal(fs.readFileSync(path.join(data, "phone-log.txt"), "utf8"), "one\ntwo\n");
    assert.deepEqual(await (await send("", "whole\n")).json(), { bytes: 6 });
    assert.equal(fs.readFileSync(path.join(data, "phone-log.txt"), "utf8"), "whole\n");
  } finally {
    child.kill("SIGTERM");
  }
});
