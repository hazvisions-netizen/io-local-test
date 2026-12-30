import assert from "node:assert/strict";
import { after, test } from "node:test";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { expandLog, keepWords, wordsIn } from "../glasses-log.mjs";

const relay = path.resolve(import.meta.dirname, "..");
const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "glasses-log-test-"));
after(() => fs.rmSync(scratch, { recursive: true, force: true }));

// As the firmware writes it: `a_coded_line_is_what_the_relay_reads` in io-local-hal/src/uart.rs.
const LINE = "~k3f2ab01f3a\x1eb\x1f2.50491\n";
const words = { "01f3": ["[T] ", " is ", " µT"], "0200": ["[T] over"] };
const of = (id) => (id === "k3f2ab" ? words : null);
const code = (id, at, body) => {
  let sum = 0;
  for (const byte of Buffer.from(at + body)) sum = (sum * 31 + byte) & 0xffff;
  return `~${id}${at}${body}${sum.toString(16).padStart(4, "0")}\n`;
};
const expand = (text, from = of) => expandLog(Buffer.from(text), from).toString();

test("a coded line becomes the firmware's sentence, and plain lines stay as they are", () => {
  assert.equal(expand(LINE), "[T] a\nb is 2.5 µT\n");
  assert.equal(expand(code("k3f2ab", "0200", "")), "[T] over\n");
  assert.equal(expand(code("k3f2ab", "01f3", "\x1f")), "[T]  is  µT\n");
  const plain = "[LAST] the run before lasted 9 s\n~\n~not a code\n\n[IO-LOCAL-PANIC] x\n";
  assert.equal(expand(plain), plain);
  const cut = Buffer.from([0xc2, 0x0a, 0xb5, 0xff, 0x0a]);
  assert.deepEqual(expandLog(cut, of), cut);
});

test("a line of another build is shown as codes, never as a sentence", () => {
  const other = code("zzzzz2", "01f3", "7\x1f8");
  assert.equal(expand(other + LINE), "[log code, no words for this build] ~zzzzz2 01f3 7 | 8\n[T] a\nb is 2.5 µT\n");
});

test("a damaged line, an unknown code and a wrong number of values are shown as codes", () => {
  assert.match(expand(LINE.replace("2.5", "3.5")), /^\[log code, damaged\] ~k3f2ab 01f3 a \/ b \| 3\.5\n$/);
  assert.match(expand(LINE.replace("01f3", "0200")), /^\[log code, damaged\]/);
  assert.match(expand(code("k3f2ab", "0300", "")), /^\[log code, not in this build's words\]/);
  assert.match(expand(code("k3f2ab", "01f3", "one")), /^\[log code, not in this build's words\]/);
  assert.match(expand(code("k3f2ab", "0200", "one")), /^\[log code, not in this build's words\]/);
});

test("words are read from the first folder that has them whole, and outlive the build folder", () => {
  const [built, kept] = ["built", "kept"].map((name) => path.join(scratch, name));
  fs.mkdirSync(built);
  const put = (id, table, age) => {
    fs.writeFileSync(path.join(built, `${id}.json`), table);
    fs.utimesSync(path.join(built, `${id}.json`), age, age);
  };
  put("k3f2ab", JSON.stringify({ id: "k3f2ab", lines: words }), 3000);
  put("aaaaa2", JSON.stringify({ id: "k3f2ab", lines: words }), 2000); // under a wrong name
  put("bbbbb2", "{", 1000);
  keepWords(path.join(scratch, "none"), kept);
  keepWords(built, kept, 2);
  assert.deepEqual(fs.readdirSync(kept).sort(), ["aaaaa2.json", "k3f2ab.json"]);
  fs.rmSync(built, { recursive: true });
  const read = wordsIn([built, kept]);
  assert.deepEqual(read("k3f2ab"), words);
  assert.equal(read("aaaaa2"), null);
  assert.equal(read("bbbbb2"), null);
});

test("the relay keeps the log expanded, in both places", async () => {
  const [data, payload] = ["data", "payload"].map((name) => path.join(scratch, name));
  fs.mkdirSync(path.join(payload, "log-words"), { recursive: true });
  fs.writeFileSync(path.join(payload, "log-words/k3f2ab.json"), JSON.stringify({ id: "k3f2ab", lines: words }));
  const port = 21000 + Math.floor(Math.random() * 1000);
  const child = spawn(process.execPath, ["server.mjs"], {
    cwd: relay, stdio: ["ignore", "pipe", "pipe"],
    env: { ...process.env, GLASSES_RELAY_PORT: String(port), GLASSES_DATA_DIR: data, GLASSES_IO_LOCAL_PAYLOAD: payload, GLASSES_RELEASE_WORDS: "off" },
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
    const sent = `[LAST] plain\n${LINE}${code("zzzzz2", "0001", "5")}`;
    const reply = await fetch(`http://127.0.0.1:${port}/api/glasses-log`, { method: "POST", body: sent });
    assert.equal((await reply.json()).bytes, Buffer.byteLength(sent));
    const want = "[LAST] plain\n[T] a\nb is 2.5 µT\n[log code, no words for this build] ~zzzzz2 0001 5\n";
    assert.equal(fs.readFileSync(path.join(data, "glasses-log.txt"), "utf8"), want);
    const [dated] = fs.readdirSync(path.join(data, "glasses-logs"));
    assert.equal(fs.readFileSync(path.join(data, "glasses-logs", dated), "utf8"), want);
  } finally {
    child.kill("SIGTERM");
  }
});
