import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { channel, pairStats, MAX_BYTES, SKIP_MS, afterStart, checkRequest, levels, micTestDesk, nearSpeechRate, perSecond, resample, wavFile, wordCount } from "../mictest.mjs";
import { plainWav } from "../translate.mjs";

// A microphone test from the route to the files it leaves, with a stand-in for the speech server, so nothing
// leaves this machine and nothing is asked of the graphics card.
const relay = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "glasses-mictest-test-"));
const SAID = "hello from the glasses";

/** 16-bit little-endian samples from numbers. */
function pcm(values) {
  const out = Buffer.alloc(values.length * 2);
  values.forEach((value, i) => out.writeInt16LE(value, i * 2));
  return out;
}
const values = (samples) => Array.from({ length: samples.length / 2 }, (_, i) => samples.readInt16LE(i * 2));
/** A tone, `seconds` long. */
const tone = (rate, seconds, hz = 440, loud = 9000) =>
  pcm(Array.from({ length: Math.round(rate * seconds) }, (_, i) => Math.round(Math.sin((i * 2 * Math.PI * hz) / rate) * loud)));

after(() => fs.rmSync(scratch, { recursive: true, force: true }));

test("a WAV header says one channel of 16-bit samples at the rate given, and the sound follows it untouched", () => {
  const samples = pcm([-1000, -963, -926, 32767]);
  const file = wavFile(samples, 16000);
  assert.equal(file.length, 44 + 8);
  assert.equal(file.toString("latin1", 0, 4), "RIFF");
  assert.equal(file.readUInt32LE(4), 36 + 8);
  assert.equal(file.toString("latin1", 8, 16), "WAVEfmt ");
  assert.deepEqual([file.readUInt32LE(16), file.readUInt16LE(20), file.readUInt16LE(22)], [16, 1, 1]);
  assert.deepEqual([file.readUInt32LE(24), file.readUInt32LE(28), file.readUInt16LE(32), file.readUInt16LE(34)], [16000, 32000, 2, 16]);
  assert.equal(file.toString("latin1", 36, 40), "data");
  assert.equal(file.readUInt32LE(40), 8);
  assert.ok(file.subarray(44).equals(samples));
  // What the relay's own speech path takes without ffmpeg.
  assert.ok(plainWav(file));
  // A measured rate is rounded for the header, which has no room for a fraction.
  assert.equal(wavFile(samples, 15873.6).readUInt32LE(24), 15874);
  assert.equal(wavFile(samples, 15873.6).readUInt32LE(28), 31748);
});

test("resampling keeps the length in time and the shape of the sound", () => {
  // Twice as many samples: every other one is the original, and those between are half way.
  assert.deepEqual(values(resample(pcm([0, 100, 200, -200]), 8000, 16000)), [0, 50, 100, 150, 200, 0, -200, -200]);
  // Half as many: every other one.
  assert.deepEqual(values(resample(pcm([1, 2, 3, 4, 5, 6]), 32000, 16000)), [1, 3, 5]);
  // The same rate changes nothing.
  const same = tone(16000, 0.1);
  assert.ok(resample(same, 16000, 16000).equals(same));
  // A second at 15 kHz is a second at 16 kHz, and a 440 Hz tone still crosses zero 880 times in it.
  const slow = resample(tone(15000, 1), 15000);
  assert.equal(slow.length, 32000);
  const crossings = levels(slow, 16000).zeroCrossings;
  assert.ok(Math.abs(crossings - 880) <= 2, `crossings ${crossings}`);
  // The loudest samples stay in range.
  assert.deepEqual(values(resample(pcm([32767, -32768, 32767]), 16000, 48000)).filter((v) => v > 32767 || v < -32768), []);
  assert.equal(resample(Buffer.alloc(0), 8000).length, 0);
});

test("only a rate within a fifth of a percent of 16 kHz goes to the speech server as it is", () => {
  assert.ok(nearSpeechRate(16000) && nearSpeechRate(16000.123) && nearSpeechRate(15970) && nearSpeechRate(16032));
  assert.ok(!nearSpeechRate(15960) && !nearSpeechRate(16040) && !nearSpeechRate(8000));
});

test("the levels say how loud a clip was", () => {
  const loud = levels(pcm([100, -100, 100, -100, 32767, -32768, 0, 0]), 4);
  assert.equal(loud.samples, 8);
  assert.equal(loud.seconds, 2);
  assert.deepEqual([loud.min, loud.max], [-32768, 32767]);
  assert.equal(loud.mean, round2((100 - 100 + 100 - 100 + 32767 - 32768) / 8));
  assert.equal(loud.rms, Number(Math.sqrt((4 * 100 * 100 + 32767 ** 2 + 32768 ** 2) / 8).toFixed(1)));
  // Half a second is two samples at this rate.
  assert.deepEqual(loud.rmsPerHalfSecond, [100, 100, Number(Math.sqrt((32767 ** 2 + 32768 ** 2) / 2).toFixed(1)), 0]);
  assert.equal(loud.atRails, 0.25);
  // 100 to -100 three times, up to 32767, down to -32768, up to 0.
  assert.equal(loud.zeroCrossings, 6);

  const quiet = levels(pcm([0, 0, 0]), 16000);
  assert.deepEqual([quiet.min, quiet.max, quiet.mean, quiet.rms, quiet.rmsDb, quiet.atRails, quiet.zeroCrossings], [0, 0, 0, 0, null, 0, 0]);
  // A part of a half second at the end is counted by itself.
  assert.equal(levels(tone(16000, 1.2), 16000).rmsPerHalfSecond.length, 3);
  // Full scale is 0 dB.
  assert.equal(levels(pcm([-32768, -32768]), 16000).rmsDb, 0);
  assert.deepEqual(levels(Buffer.alloc(0), 16000).rmsPerHalfSecond, []);
});
const round2 = (value) => Number(value.toFixed(2));

test("the first tenth of a second is left out of what is listened to, unless the clip is very short", () => {
  assert.equal(SKIP_MS, 100);
  const second = tone(16000, 1);
  const cut = afterStart(second, 16000);
  assert.equal(cut.skippedMs, 100);
  assert.ok(cut.samples.equals(second.subarray(3200)));
  // Half a second is cut; a sample less is not.
  assert.deepEqual([afterStart(tone(16000, 0.5), 16000).skippedMs, afterStart(tone(16000, 0.5), 16000).samples.length], [100, 2 * 6400]);
  const short = pcm(Array.from({ length: 7999 }, (_, i) => i));
  assert.deepEqual(afterStart(short, 16000), { samples: short, skippedMs: 0 });
  // At another rate it is still a tenth of a second.
  assert.equal(afterStart(tone(8000, 1), 8000).samples.length, 2 * 7200);
  assert.deepEqual(afterStart(Buffer.alloc(0), 16000), { samples: Buffer.alloc(0), skippedMs: 0 });
});

test("word counts", () => {
  assert.equal(wordCount(""), 0);
  assert.equal(wordCount("  \n "), 0);
  assert.equal(wordCount(" one  two\nthree "), 3);
  assert.equal(wordCount(undefined), 0);
});

test("a request is checked before anything is kept", () => {
  const body = pcm([1, 2, 3, 4]);
  assert.deepEqual(checkRequest({ body, mrate: "16000123", how: "1", version: "iOrange 0.1.0" }),
    { samples: body, mrate: 16000123, rate: 16000.123, how: 1, version: "iOrange 0.1.0", pin: null });
  // The phone may not know how it was read or what the glasses run.
  assert.deepEqual(checkRequest({ body, mrate: "8000000", how: null, version: null }),
    { samples: body, mrate: 8000000, rate: 8000, how: 0, version: null, pin: null });
  // Which of a test's two clips it is: one of two words, or nothing.
  for (const pin of ["found", "high"]) assert.equal(checkRequest({ body, mrate: "16000000", how: "1", pin }).pin, pin);
  for (const pin of ["", "low", "HIGH", "found ", 1, undefined, "../x"]) assert.equal(checkRequest({ body, mrate: "16000000", how: "1", pin }).pin, null);
  // A name is kept short and printable.
  assert.equal(checkRequest({ body, mrate: "16000000", how: "2", version: "Orange\n\u0007" + "x".repeat(200) }).version, "Orange" + "x".repeat(74));
  const refused = (request, status) => assert.throws(() => checkRequest(request), (error) => error.status === status);
  refused({ body: Buffer.alloc(0), mrate: "16000000", how: "1" }, 400);
  refused({ body: "not bytes", mrate: "16000000", how: "1" }, 400);
  refused({ body: Buffer.alloc(3), mrate: "16000000", how: "1" }, 400);
  refused({ body: Buffer.alloc(MAX_BYTES + 2), mrate: "16000000", how: "1" }, 413);
  for (const mrate of [null, "", "16000", "3999999", "96000001", "-16000000", "1.6e7", "16000000.5", "abc", "99999999999"]) {
    refused({ body, mrate, how: "1" }, 400);
  }
  for (const how of ["3", "-1", "x", "1.5"]) refused({ body, mrate: "16000000", how }, 400);
  assert.equal(checkRequest({ body: Buffer.alloc(MAX_BYTES), mrate: "16000000", how: "1" }).samples.length, MAX_BYTES);
});

test("a clip is kept as a private WAV with what was made of it beside it, and the words go nowhere else", async () => {
  const data = path.join(scratch, "unit");
  const given = [];
  const printed = [];
  const log = console.log;
  console.log = (...parts) => printed.push(parts.join(" "));
  try {
    const desk = micTestDesk({
      dataDir: data, now: () => new Date("2026-12-25T10:11:12.345Z"),
      transcribe: async (wav) => { given.push(wav); return ` ${SAID}\n`; },
    });
    const samples = tone(16000, 1);
    const reply = await desk.save({ body: samples, mrate: "16000123", how: "1", version: "iOrange 0.1.0", pin: "found" });
    assert.deepEqual(reply, { ok: true, seconds: 1, rate: 16000.123, how: 1, pin: "found", words: 4, speech: true, file: "2026-12-25T10-11-12-345Z.wav", transcribed: true });

    const folder = path.join(data, "mic-tests");
    assert.equal(desk.folder, folder);
    assert.equal(fs.statSync(folder).mode & 0o777, 0o700);
    assert.deepEqual(fs.readdirSync(folder).sort(), ["2026-12-25T10-11-12-345Z.json", "2026-12-25T10-11-12-345Z.wav"]);
    for (const name of fs.readdirSync(folder)) assert.equal(fs.statSync(path.join(folder, name)).mode & 0o777, 0o600);
    const wav = fs.readFileSync(path.join(folder, reply.file));
    assert.equal(wav.readUInt32LE(24), 16000);
    assert.ok(wav.subarray(44).equals(samples));
    // So near 16 kHz that the speech server is given the very same samples, from a tenth of a second in.
    assert.equal(given.length, 1);
    assert.ok(plainWav(given[0]) && given[0].subarray(44).equals(samples.subarray(3200)));

    const record = JSON.parse(fs.readFileSync(path.join(folder, "2026-12-25T10-11-12-345Z.json"), "utf8"));
    assert.deepEqual(Object.keys(record), ["time", "file", "seconds", "rate", "mrate", "how", "version", "pin", "resampled", "skippedMs", "levels", "levelsWhole", "transcribed", "transcript", "words"]);
    assert.deepEqual([record.time, record.file, record.seconds, record.rate, record.mrate, record.how, record.version, record.pin, record.resampled, record.skippedMs],
      ["2026-12-25T10:11:12.345Z", reply.file, 1, 16000.123, 16000123, 1, "iOrange 0.1.0", "found", false, 100]);
    assert.deepEqual([record.transcribed, record.transcript, record.words], [true, SAID, 4]);
    // The levels are of what was listened to; the whole clip's are beside them.
    assert.deepEqual([record.levels.samples, record.levels.seconds, record.levelsWhole.samples, record.levelsWhole.seconds], [14400, 0.9, 16000, 1]);
    assert.equal(record.levels.rmsPerHalfSecond.length, 2);
    assert.equal(record.levelsWhole.rmsPerHalfSecond.length, 2);
    assert.ok(Math.abs(record.levels.rms - 9000 / Math.SQRT2) < 5);

    // A second in the same millisecond gets a name of its own; nothing is written over.
    const again = await desk.save({ body: samples, mrate: "16000123", how: "2", version: "" });
    assert.equal(again.file, "2026-12-25T10-11-12-345Z-1.wav");
    assert.equal(again.pin, null);
    assert.equal(fs.readdirSync(folder).length, 4);

    // The journal has a line for each, with how many words and none of them.
    assert.equal(printed.length, 2);
    assert.match(printed[1], / how=2 pin=- /);
    assert.match(printed[0], /^mic test: 1\.0s at 16000\.123 Hz how=1 pin=found rms=[\d.]+ words=4$/);
    assert.ok(!printed.join("\n").includes("hello") && !JSON.stringify([reply, again]).includes("hello"));
  } finally {
    console.log = log;
  }
});

test("a clip at another rate keeps its own rate on disk and is resampled for the speech server only", async () => {
  const data = path.join(scratch, "slow");
  const given = [];
  const log = console.log;
  console.log = () => {};
  try {
    const desk = micTestDesk({ dataDir: data, transcribe: async (wav) => { given.push(wav); return ""; } });
    const samples = tone(15000, 2);
    const reply = await desk.save({ body: samples, mrate: "15000400", how: "2", version: "iOrange 0.1.0" });
    assert.deepEqual([reply.seconds, reply.rate, reply.how, reply.words, reply.speech, reply.transcribed], [2, 15000.4, 2, 0, false, true]);
    const folder = path.join(data, "mic-tests");
    const wav = fs.readFileSync(path.join(folder, reply.file));
    assert.equal(wav.readUInt32LE(24), 15000);
    assert.ok(wav.subarray(44).equals(samples));
    assert.ok(plainWav(given[0]));
    // A tenth of a second, 1500 samples at this rate, is not sent.
    assert.equal(given[0].length, 44 + 2 * Math.round(28500 * 16000 / 15000.4));
    const record = JSON.parse(fs.readFileSync(path.join(folder, reply.file.replace(".wav", ".json")), "utf8"));
    assert.deepEqual([record.resampled, record.transcript, record.words, record.levels.seconds, record.levelsWhole.seconds, record.skippedMs, record.pin],
      [true, "", 0, 1.9, 2, 100, null]);
  } finally {
    console.log = log;
  }
});

test("a clip of two channels in turn is kept as two files, and what is between them is told without their words", async () => {
  const data = path.join(scratch, "pair");
  const lines = [];
  const log = console.log;
  console.log = (line) => lines.push(String(line));
  try {
    // The second channel is the first three samples later, at half the size.
    const frames = 32000;
    const wave = (i) => Math.round(4000 * Math.sin(i * 0.21) + 2500 * Math.sin(i * 0.037) + 900 * Math.sin(i * 1.3));
    const body = Buffer.alloc(frames * 4);
    for (let i = 0; i < frames; i++) {
      body.writeInt16LE(wave(i), i * 4);
      body.writeInt16LE(Math.round(wave(i - 3) / 2), i * 4 + 2);
    }
    assert.ok(channel(body, 0).equals(Buffer.from(Int16Array.from({ length: frames }, (_, i) => wave(i)).buffer)));
    let asked = 0;
    const desk = micTestDesk({ dataDir: data, transcribe: async () => (asked++ ? "" : "one two three") });
    const reply = await desk.save({ body, mrate: "32000000", how: "1", version: "iOrange", pair: "1", who: "wearer" });
    assert.deepEqual([reply.ok, reply.pair, reply.who, reply.seconds, reply.rate, reply.lag, reply.lagLow, reply.levelDb], [true, 1, "wearer", 1.9, 16000, 3, 3, -6]);
    assert.ok(reply.alike > 0.99 && reply.alikeLow > 0.99 && reply.loudnessAlike > 0.5, JSON.stringify(reply));
    assert.deepEqual(reply.channels.map((c) => c.words), [3, 0]);
    assert.ok(!JSON.stringify(reply).includes("two"), "the words do not go back to the phone");
    assert.ok(!lines.join("\n").includes("two three"), "nor into the journal");
    const folder = path.join(data, "mic-tests");
    for (const file of reply.files) {
      const wav = fs.readFileSync(path.join(folder, file));
      assert.equal(wav.length, 44 + frames * 2);
      assert.equal(fs.statSync(path.join(folder, file)).mode & 0o777, 0o600);
    }
    const record = JSON.parse(fs.readFileSync(path.join(folder, reply.files[0].replace("-0.wav", ".json")), "utf8"));
    assert.deepEqual([record.name, record.who, record.channels[0].transcript, record.between.lag], ["left+front", "wearer", "one two three", 3]);
    // The same channel twice is the same; a flat one is nothing.
    const same = pairStats(channel(body, 0), channel(body, 0), 16000);
    assert.deepEqual([same.alike, same.lag, same.levelDb], [1, 0, 0]);
    const flat = pairStats(channel(body, 0), Buffer.alloc(frames * 2), 16000);
    assert.deepEqual([flat.alike, flat.lag, flat.levelDb], [null, null, null]);
    // What is not a pair, or not whole pairs, is refused; without a pair nothing changes.
    assert.throws(() => checkRequest({ body, mrate: "32000000", how: "1", pair: "5" }), { status: 400 });
    assert.throws(() => checkRequest({ body: body.subarray(2), mrate: "32000000", how: "1", pair: "0" }), { status: 400 });
    assert.equal(checkRequest({ body, mrate: "16000000", how: "1" }).pair, undefined);
  } finally {
    console.log = log;
  }
});

test("when the speech server cannot be asked the clip is kept all the same, and the reply says so", async () => {
  const data = path.join(scratch, "deaf");
  const log = console.log;
  console.log = () => {};
  try {
    const desk = micTestDesk({
      dataDir: data,
      transcribe: async () => { throw Object.assign(new Error("The speech server on the desktop is not running."), { status: 503 }); },
    });
    const reply = await desk.save({ body: tone(16000, 0.5), mrate: "16000000", how: "1", version: null });
    assert.deepEqual([reply.ok, reply.words, reply.speech, reply.transcribed, reply.note], [true, 0, false, false, "The speech server on the desktop is not running."]);
    const folder = path.join(data, "mic-tests");
    assert.ok(fs.existsSync(path.join(folder, reply.file)));
    const record = JSON.parse(fs.readFileSync(path.join(folder, reply.file.replace(".wav", ".json")), "utf8"));
    assert.deepEqual([record.transcribed, record.note, record.transcript, record.words, record.version], [false, reply.note, "", 0, null]);

    // An error that was not made for the phone to read is not passed on to it.
    const broken = micTestDesk({ dataDir: data, transcribe: async () => { throw new Error("secret detail"); } });
    assert.equal((await broken.save({ body: tone(16000, 0.5), mrate: "16000000", how: "1" })).note, "The desktop could not transcribe it.");

    // A clip too short to cut is measured and listened to whole.
    const heard = [];
    const brief = micTestDesk({ dataDir: path.join(scratch, "brief"), transcribe: async (wav) => { heard.push(wav); return ""; } });
    const quick = await brief.save({ body: tone(16000, 0.3), mrate: "16000000", how: "1", pin: "high" });
    const kept = JSON.parse(fs.readFileSync(path.join(brief.folder, quick.file.replace(".wav", ".json")), "utf8"));
    assert.deepEqual([kept.skippedMs, kept.levels.samples, kept.levelsWhole.samples, kept.pin, heard[0].length], [0, 4800, 4800, "high", 44 + 9600]);

    // A clip that is refused leaves nothing behind.
    const before = fs.readdirSync(folder).length;
    await assert.rejects(desk.save({ body: Buffer.alloc(5), mrate: "16000000", how: "1" }), (error) => error.status === 400);
    assert.equal(fs.readdirSync(folder).length, before);
  } finally {
    console.log = log;
  }
});

// --- the route, on a scratch relay with a stand-in speech server ---------------------------------------------

const data = path.join(scratch, "data");
const port = 23000 + Math.floor(Math.random() * 1000);
const base = `http://127.0.0.1:${port}`;
let child;
let whisper;
let output = "";
let deaf = false;
const heard = [];

before(async () => {
  whisper = await new Promise((resolve) => {
    const server = http.createServer((request, response) => {
      const chunks = [];
      request.on("data", (chunk) => chunks.push(chunk));
      request.on("end", () => {
        heard.push(Buffer.concat(chunks));
        response.writeHead(deaf ? 500 : 200, { "content-type": "application/json" });
        response.end(JSON.stringify({ text: SAID }));
      });
    });
    server.listen(0, "127.0.0.1", () => resolve(server));
  });
  child = spawn(process.execPath, ["server.mjs"], {
    cwd: relay,
    env: {
      ...process.env, GLASSES_RELAY_PORT: String(port), GLASSES_DATA_DIR: data,
      GLASSES_WHISPER_URL: `http://127.0.0.1:${whisper.address().port}`,
      // No voice models in the scratch folder: the recording goes straight to the stand-in.
      GLASSES_VOICE_MODELS: path.join(scratch, "no-models"),
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  child.stdout.on("data", (chunk) => { output += chunk; });
  child.stderr.on("data", (chunk) => { output += chunk; });
  const deadline = Date.now() + 10_000;
  while (!output.includes("glasses relay on")) {
    if (child.exitCode !== null) throw new Error(`Relay exited: ${output}`);
    if (Date.now() > deadline) throw new Error(`Relay did not start: ${output}`);
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
});

after(() => {
  child?.kill("SIGTERM");
  whisper?.close();
});

const post = async (query, body) => {
  const response = await fetch(`${base}/api/mic-test?${query}`, { method: "POST", headers: { "content-type": "application/octet-stream" }, body });
  return { status: response.status, body: await response.json() };
};

test("the relay's route keeps a clip, has it transcribed, and tells the phone how many words and not which", async () => {
  const samples = tone(16000, 1);
  const { status, body } = await post("mrate=16000250&how=1&version=iOrange%200.1.0&pin=high", samples);
  assert.equal(status, 200);
  assert.deepEqual({ ...body, file: "" }, { ok: true, seconds: 1, rate: 16000.25, how: 1, pin: "high", words: 4, speech: true, file: "", transcribed: true });
  assert.match(body.file, /^\d{4}-\d\d-\d\dT\d\d-\d\d-\d\d-\d{3}Z\.wav$/);
  const folder = path.join(data, "mic-tests");
  assert.equal(fs.statSync(folder).mode & 0o777, 0o700);
  assert.equal(fs.statSync(path.join(folder, body.file)).mode & 0o777, 0o600);
  const beside = path.join(folder, body.file.replace(".wav", ".json"));
  assert.equal(fs.statSync(beside).mode & 0o777, 0o600);
  const record = JSON.parse(fs.readFileSync(beside, "utf8"));
  assert.deepEqual([record.transcript, record.words, record.version, record.how, record.mrate, record.pin, record.skippedMs], [SAID, 4, "iOrange 0.1.0", 1, 16000250, "high", 100]);
  assert.deepEqual([record.levels.samples, record.levelsWhole.samples], [14400, 16000]);
  assert.ok(fs.readFileSync(path.join(folder, body.file)).subarray(44).equals(samples));
  // The speech server was given the clip once, as a WAV.
  assert.equal(heard.length, 1);
  assert.ok(heard[0].includes(Buffer.concat([Buffer.from("RIFF"), Buffer.alloc(0)])));
  // The journal names the route and the count; the words are in the file and nowhere else.
  assert.ok(output.includes("POST /api/mic-test"));
  assert.match(output, /mic test: 1\.0s at 16000\.25 Hz how=1 pin=high rms=[\d.]+ words=4/);
  assert.ok(!output.includes("hello"));
});

test("a minute of listening is kept whole, with how loud each second was and where the silence is", async () => {
  // A second of talk, a second the glasses left out, half a second of talk.
  const sound = Buffer.concat([tone(16000, 1, 440, 4000), Buffer.alloc(32000), tone(16000, 0.5, 440, 2000)]);
  assert.deepEqual(perSecond(sound, 16000).map((second) => second.peak > 0), [true, false, true]);
  assert.deepEqual(perSecond(sound, 16000)[1], { rms: 0, peak: 0 });
  assert.ok(Math.abs(perSecond(sound, 16000)[0].rms - 4000 / Math.SQRT2) < 5);

  const asked = checkRequest({ body: sound, mrate: "16000000", how: "stream", gaps: "1000+1000" });
  assert.deepEqual([asked.how, asked.gaps], ["stream", [{ atMs: 1000, ms: 1000 }]]);
  assert.deepEqual(checkRequest({ body: sound, mrate: "16000000", how: "stream" }).gaps, []);
  assert.throws(() => checkRequest({ body: sound, mrate: "16000000", how: "stream", gaps: "1000-1000" }), { status: 400 });
  assert.throws(() => checkRequest({ body: sound, mrate: "16000000", how: "streams" }), { status: 400 });
  // A test clip says nothing about silence, whatever is sent with it.
  assert.equal(checkRequest({ body: sound, mrate: "16000000", how: "1", gaps: "1000+1000" }).gaps, undefined);

  const { status, body } = await post("mrate=16000000&how=stream&gaps=1000%2B1000&version=iOrange%20test", sound);
  assert.equal(status, 200);
  assert.deepEqual([body.ok, body.how, body.seconds, body.words], [true, "stream", 2.5, 4]);
  const folder = path.join(data, "mic-tests");
  const record = JSON.parse(fs.readFileSync(path.join(folder, body.file.replace(/\.wav$/, ".json")), "utf8"));
  assert.deepEqual([record.how, record.skippedMs, record.silentMs, record.gaps], ["stream", 0, 1000, [{ atMs: 1000, ms: 1000 }]]);
  assert.equal(record.perSecond.length, 3);
  assert.deepEqual(record.perSecond[1], { rms: 0, peak: 0 });
  // The file is the whole minute, its first tenth of a second too.
  assert.ok(fs.readFileSync(path.join(folder, body.file)).subarray(44).equals(sound));
  assert.equal(fs.statSync(path.join(folder, body.file)).mode & 0o777, 0o600);
  assert.ok(!output.includes("hello"));
});

test("the route refuses what is not a clip, and keeps one the speech server would not take", async () => {
  const folder = path.join(data, "mic-tests");
  const kept = fs.readdirSync(folder).length;
  assert.equal((await post("mrate=16000000&how=1", Buffer.alloc(3))).status, 400);
  assert.equal((await post("how=1", tone(16000, 0.2))).status, 400);
  assert.equal((await post("mrate=500&how=1", tone(16000, 0.2))).status, 400);
  assert.equal((await post("mrate=16000000&how=7", tone(16000, 0.2))).status, 400);
  // One that is too large is cut off as it arrives: the relay says so, or has already hung up.
  const large = await post("mrate=16000000&how=1", Buffer.alloc(MAX_BYTES + 2)).catch(() => ({ status: 413 }));
  assert.equal(large.status, 413);
  assert.equal(fs.readdirSync(folder).length, kept);

  deaf = true;
  const { status, body } = await post("mrate=16000000&how=2&pin=sideways", tone(16000, 0.5));
  deaf = false;
  assert.equal(status, 200);
  assert.deepEqual([body.ok, body.words, body.speech, body.transcribed, body.how, body.pin], [true, 0, false, false, 2, null]);
  assert.equal(typeof body.note, "string");
  assert.equal(fs.readdirSync(folder).length, kept + 2);
});

