import assert from "node:assert/strict";
import { test } from "node:test";
import { unpacked } from "../adpcm.mjs";
import { alreadyKept, clipName, inTurn } from "../once.mjs";
import { plainWav } from "../translate.mjs";

// Sound as Lens packs it, and a clip that is sent twice.

const HEAD = 60;
function file({ format = 0x11, rate = 16000, align = 256, count, blocks }) {
  const out = Buffer.alloc(HEAD);
  out.write("RIFF", 0); out.write("WAVEfmt ", 8);
  out.writeUInt32LE(20, 16); out.writeUInt16LE(format, 20); out.writeUInt16LE(1, 22);
  out.writeUInt32LE(rate, 24); out.writeUInt32LE(8110, 28); out.writeUInt16LE(align, 32); out.writeUInt16LE(4, 34);
  out.writeUInt16LE(2, 36); out.writeUInt16LE((align - 4) * 2 + 1, 38);
  out.write("fact", 40); out.writeUInt32LE(4, 44); out.writeUInt32LE(count, 48);
  out.write("data", 52); out.writeUInt32LE(blocks.length, 56);
  out.writeUInt32LE(HEAD - 8 + blocks.length, 4);
  return Buffer.concat([out, blocks]);
}

test("packed sound is undone by the rules of IMA ADPCM, and cut to the length the file says", () => {
  const blocks = Buffer.alloc(256);
  blocks.writeInt16LE(1000, 0);
  blocks[2] = 20;
  // Step 20 is 50. Code 7 adds 6 + 50 + 25 + 12 and moves the step on by 8 to 107; code 8 then takes off 107 >> 3.
  blocks[4] = 0x87;
  const wav = unpacked(file({ count: 3, blocks }));
  assert.ok(plainWav(wav));
  assert.equal(wav.readUInt32LE(40), 6);
  assert.deepEqual([44, 46, 48].map((at) => wav.readInt16LE(at)), [1000, 1093, 1080]);
  assert.equal(unpacked(file({ count: 505, blocks })).length, 44 + 1010);
  // A count larger than there is sound for is not believed, and a last block may be cut short.
  assert.equal(unpacked(file({ count: 99999, blocks })).length, 44 + 1010);
  assert.equal(unpacked(file({ count: 99999, blocks: blocks.subarray(0, 14) })).length, 44 + 2 * 21);
});

test("anything else is left for ffmpeg", () => {
  const blocks = Buffer.alloc(256);
  for (const other of [Buffer.alloc(0), Buffer.from("RIFF"), Buffer.alloc(4000), file({ format: 1, count: 1, blocks }), file({ rate: 44100, count: 1, blocks }),
    file({ align: 4, count: 1, blocks }), file({ count: 1, blocks }).subarray(0, 50)]) assert.equal(unpacked(other), null);
});

test("a clip has a plain name or none, and its lines are found by it", () => {
  assert.equal(clipName("3E5A0C1B-7d6f"), "3E5A0C1B-7d6f");
  for (const bad of [null, "", "short", "../../etc/passwd", "a".repeat(81), 12345678]) assert.equal(clipName(bad), "");
  const lines = [{ text: "One." }, { text: "Two.", clip: "clip-0001" }, { text: "Three.", clip: "clip-0001" }];
  assert.equal(alreadyKept(lines, "clip-0001"), "Two. Three.");
  assert.equal(alreadyKept(lines, "clip-0002"), null);
  assert.equal(alreadyKept(lines, ""), null);
});

test("work on one clip is done in turn, a failure lets the next go, and other clips do not wait", async () => {
  const order = [];
  const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
  const first = inTurn("clip-0001", async () => { await wait(30); order.push("first"); throw new Error("no"); });
  const second = inTurn("clip-0001", async () => { order.push("second"); return 2; });
  const other = inTurn("clip-0002", async () => { order.push("other"); return 3; });
  await assert.rejects(first);
  assert.deepEqual([await second, await other, order], [2, 3, ["other", "first", "second"]]);
});
