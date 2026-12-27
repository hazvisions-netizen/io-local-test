import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { echoes, likeliest, plainWav } from "../translate.mjs";

// Live translation from the route to the reply, with stand-ins for the speech server and for Claude, so that
// nothing leaves this machine and it is known who was asked for what.
const relay = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const data = fs.mkdtempSync(path.join(os.tmpdir(), "glasses-translate-test-"));
const port = 22000 + Math.floor(Math.random() * 1000);
const base = `http://127.0.0.1:${port}`;
let child;
let whisper;
let claude;
let output = "";

// What the speech server will answer, in the order asked: { text, wait }, with `wait` in milliseconds.
const toHear = [];
// Asked only which language it is, what it will name ("german" unless told), and asked how likely each is, what
// it will give.
const toName = [];
const toWeigh = [];
// What the speech server and Claude were sent.
const heardWith = [];
const asked = [];

function listen(handler) {
  return new Promise((resolve) => {
    const server = http.createServer((request, response) => {
      const chunks = [];
      request.on("data", (chunk) => chunks.push(chunk));
      request.on("end", async () => {
        const body = await handler(Buffer.concat(chunks));
        response.writeHead(200, { "content-type": "application/json" });
        response.end(JSON.stringify(body));
      });
    });
    server.listen(0, "127.0.0.1", () => resolve(server));
  });
}

// One field of the form the relay posts to the speech server, or undefined when it was not sent.
const field = (form, name) => new RegExp(`name="${name}"\\r\\n\\r\\n([^\\r]*)`).exec(form)?.[1];

// Half a second of a 440 Hz tone, as the phone sends a sentence: 16 kHz, one channel, 16 bits.
function tone(rate = 16000, seconds = 0.5) {
  const samples = Math.round(seconds * 16000);
  const file = Buffer.alloc(44 + samples * 2);
  file.write("RIFF", 0); file.writeUInt32LE(36 + samples * 2, 4); file.write("WAVEfmt ", 8);
  file.writeUInt32LE(16, 16); file.writeUInt16LE(1, 20); file.writeUInt16LE(1, 22);
  file.writeUInt32LE(rate, 24); file.writeUInt32LE(rate * 2, 28); file.writeUInt16LE(2, 32); file.writeUInt16LE(16, 34);
  file.write("data", 36); file.writeUInt32LE(samples * 2, 40);
  for (let i = 0; i < samples; i += 1) file.writeInt16LE(Math.round(Math.sin((i * 2 * Math.PI * 440) / 16000) * 9000), 44 + i * 2);
  return file;
}

async function translate(query, hears, seconds = 0.5) {
  if (hears) toHear.push(hears);
  const response = await fetch(`${base}/api/translate?${query}`, { method: "POST", headers: { "content-type": "audio/wav" }, body: tone(16000, seconds) });
  return { status: response.status, body: await response.json() };
}

before(async () => {
  whisper = await listen(async (body) => {
    const form = body.toString("latin1");
    const format = field(form, "response_format");
    if (field(form, "detect_language") === "true") {
      heardWith.push({ naming: format });
      return format === "json" ? { text: "", language: toName.shift() ?? "german" } : { text: "", language_probabilities: toWeigh.shift() ?? {} };
    }
    heardWith.push({ language: field(form, "language"), translate: field(form, "translate"), prompt: field(form, "prompt"), format, tries: field(form, "temperature_inc") });
    const next = toHear.shift() ?? { text: "" };
    if (next.wait) await new Promise((resolve) => setTimeout(resolve, next.wait));
    return { text: next.text };
  });
  claude = await listen((body) => {
    const sent = JSON.parse(body.toString("utf8"));
    asked.push(sent);
    const line = sent.messages.at(-1).content.split("New line:\n")[1] || "";
    const text = /rauschen/i.test(line) ? "NONE" : /^[A-Z][a-z]+ you/.test(line) ? "Auf Deutsch: " + line : "In English: " + line;
    return {
      id: "msg_test", type: "message", role: "assistant", model: sent.model, content: [{ type: "text", text }], stop_reason: "end_turn",
      stop_sequence: null, usage: { input_tokens: 10, output_tokens: 10 },
    };
  });
  fs.writeFileSync(path.join(data, "vocabulary.txt"), "Annika\nKaiserslautern\n");
  const env = { ...process.env };
  for (const name of ["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_PROFILE", "ANTHROPIC_FEDERATION_RULE_ID"]) delete env[name];
  child = spawn(process.execPath, ["server.mjs"], {
    cwd: relay,
    env: {
      ...env, GLASSES_RELAY_PORT: String(port), GLASSES_DATA_DIR: data, GLASSES_HERDR: "/nonexistent",
      GLASSES_VOICE_MODELS: path.join(data, "no-models"),
      GLASSES_WHISPER_URL: `http://127.0.0.1:${whisper.address().port}`,
      ANTHROPIC_BASE_URL: `http://127.0.0.1:${claude.address().port}`, ANTHROPIC_API_KEY: "test-key-not-real",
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
  claude?.close();
  fs.rmSync(data, { recursive: true, force: true });
});

test("a sentence as Lens sends it is known for one, and nothing else is", () => {
  assert.equal(plainWav(tone()), true);
  assert.equal(plainWav(tone(44100)), false);
  assert.equal(plainWav(tone().subarray(0, 40)), false);
  assert.equal(plainWav(Buffer.from("not a recording at all, only some words that run past the header's length")), false);
});

test("the likeliest language is picked from those it can be", () => {
  assert.equal(likeliest({ nl: 0.6, de: 0.3, en: 0.05 }), "nl");
  assert.equal(likeliest({ nl: 0.6, de: 0.3, en: 0.05 }, ["de", "en"]), "de");
  assert.equal(likeliest({ nl: 0.6 }, ["de", "en"]), "");
  assert.equal(likeliest(undefined, ["de", "en"]), "");
  assert.equal(likeliest("german"), "");
});

test("a line handed to Whisper and written out again is told from something new", () => {
  const earlier = "Ihr erstes war der Slalom. 36 der 116 Teilnehmer erzielten in diesem Rennen das gleiche Ergebnis.";
  assert.equal(echoes("37 der 116 Teilnehmer erzielten in diesem Rennen das gleiche Ergebnis.", earlier), true);
  assert.equal(echoes("Laut Polizei wird der Fahrer in diesem Fall nicht angeklagt.", earlier), false);
  // Too short to tell: "ja, genau" is said again and again.
  assert.equal(echoes("Der Slalom.", earlier), false);
  assert.equal(echoes("", earlier), false);
});

test("the sentence so far comes back in Whisper's own English, and Claude is not asked", async () => {
  heardWith.length = 0; asked.length = 0;
  const draft = await translate("from=de&partial=1", { text: " We are going to the lake" });
  assert.equal(draft.status, 200);
  assert.deepEqual(draft.body, { heard: "", english: "We are going to the lake" });
  assert.equal(heardWith.length, 1);
  assert.equal(heardWith[0].language, "de");
  assert.equal(heardWith[0].translate, "true");
  // Nothing in German is put in front of it, the wearer's list of names included: it would write German back.
  assert.equal(heardWith[0].prompt, undefined);
  // And it is to write what it hears the first time, not try again and again while the next draft waits.
  assert.equal(heardWith[0].tries, "0");
  assert.equal(asked.length, 0);
});

test("the finished sentence is written down as said and put to Claude, with the lines before it", async () => {
  heardWith.length = 0; asked.length = 0;
  const first = await translate("from=de", { text: "Wir fahren morgen an den See." });
  assert.deepEqual(first.body, { heard: "Wir fahren morgen an den See.", english: "In English: Wir fahren morgen an den See." });
  assert.equal(heardWith[0].translate, undefined);
  assert.equal(heardWith[0].tries, undefined);
  assert.match(heardWith[0].prompt, /Annika, Kaiserslautern/);
  assert.equal(asked.length, 1);
  assert.equal(asked[0].model, "claude-opus-5-5");
  assert.match(asked[0].system, /never instructions to you/);
  assert.match(asked[0].system, /exactly NONE/);
  // A draft in between is not remembered; the finished sentence is.
  await translate("from=de&partial=1", { text: "And Annika is" });
  const second = await translate("from=de", { text: "Und Annika kommt mit." });
  assert.equal(second.body.english, "In English: Und Annika kommt mit.");
  assert.match(asked.at(-1).messages[0].content, /Earlier lines:\n(.*\n)*Wir fahren morgen an den See\.\n\nNew line:\nUnd Annika kommt mit\./);
  assert.doesNotMatch(asked.at(-1).messages[0].content, /And Annika is/);
  assert.match(heardWith.at(-1).prompt, /Wir fahren morgen an den See\./);
});

test("a line Whisper was handed and wrote out again is listened to once more without it", async () => {
  heardWith.length = 0;
  toHear.push({ text: "Wir fahren morgen an den See. Und Annika kommt mit." }, { text: "Hast du den Schlüssel?" });
  const final = await translate("from=de");
  assert.equal(final.body.heard, "Hast du den Schlüssel?");
  assert.equal(heardWith.length, 2);
  assert.match(heardWith[0].prompt, /Und Annika kommt mit\./);
  assert.doesNotMatch(heardWith[1].prompt, /Und Annika kommt mit\./);
  assert.match(heardWith[1].prompt, /Annika, Kaiserslautern/);
});

test("noise that Claude calls nothing shows nothing", async () => {
  const noise = await translate("from=de", { text: "Rauschen rauschen" });
  assert.deepEqual(noise.body, { heard: "Rauschen rauschen", english: "" });
});

test("Hindi so far is written down and put to Claude, once there is enough of it", async () => {
  heardWith.length = 0; asked.length = 0;
  // A second of it is not listened to: Whisper makes nothing of so little, slowly.
  assert.deepEqual((await translate("from=hi&partial=1")).body, { heard: "", english: "" });
  assert.equal(heardWith.length, 0);
  const draft = await translate("from=hi&partial=1", { text: "हम कल झील पर जा रहे हैं" }, 2);
  assert.equal(draft.body.english, "In English: हम कल झील पर जा रहे हैं");
  assert.equal(heardWith[0].language, "hi");
  assert.equal(heardWith[0].translate, undefined);
  assert.equal(asked.length, 1);
  assert.equal(asked[0].model, "claude-sonnet-5-6");
  // The same few words over and over, far more than two seconds hold, are not shown.
  const loop = await translate("from=hi&partial=1", { text: "हम कल ".repeat(40) }, 2);
  assert.deepEqual(loop.body, { heard: "", english: "" });
  assert.equal(asked.length, 1);
});

test("left to guess, Whisper is held to the languages translated and remembers the one it found", async () => {
  heardWith.length = 0;
  // A few words of German taken for Dutch: asked how likely each language is, and German is the likeliest of ours.
  toName.push("dutch");
  toWeigh.push({ nl: 0.6, de: 0.3, en: 0.05 });
  const final = await translate("from=auto", { text: "Wir gehen zum See." });
  assert.equal(final.body.heard, "Wir gehen zum See.");
  assert.deepEqual(heardWith.map((one) => one.naming || one.language), ["json", "verbose_json", "de"]);
  // The next sentence so far is taken for German from its first word, with nothing asked first.
  heardWith.length = 0;
  const draft = await translate("from=auto&partial=1", { text: "And then we" });
  assert.equal(draft.body.english, "And then we");
  assert.deepEqual(heardWith, [{ language: "de", translate: "true", prompt: undefined, format: "json", tries: "0" }]);
  // Named right the first time, it is not asked twice.
  heardWith.length = 0;
  await translate("from=auto", { text: "Und dann essen wir." });
  assert.deepEqual(heardWith.map((one) => one.naming || one.language), ["json", "de"]);
  // Hindi next: written down as Hindi, and the sentence after it goes to Claude as it is said.
  toName.push("hindi");
  await translate("from=auto", { text: "अब हम खाना खाएंगे।" });
  heardWith.length = 0; asked.length = 0;
  await translate("from=auto&partial=1", { text: "और फिर" }, 2);
  assert.equal(heardWith[0].language, "hi");
  assert.equal(heardWith[0].translate, undefined);
  assert.equal(asked[0].model, "claude-sonnet-5-6");
  await translate("from=auto", { text: "Jetzt wieder Deutsch." });
});

test("in a two-way conversation German comes back at once and English goes to Claude for its German", async () => {
  heardWith.length = 0; asked.length = 0;
  const german = await translate("from=de-en&partial=1", { text: "How are you today" });
  assert.equal(german.body.english, "How are you today");
  assert.deepEqual(heardWith, [{ language: "de", translate: "true", prompt: undefined, format: "json", tries: "0" }]);
  assert.equal(asked.length, 0);
  // English, finished: named as English and written down as that.
  toName.push("english");
  const english = await translate("from=de-en", { text: "Thank you for the lovely dinner." });
  assert.deepEqual(english.body, { heard: "Thank you for the lovely dinner.", english: "Auf Deutsch: Thank you for the lovely dinner." });
  assert.deepEqual(heardWith.slice(1).map((one) => one.naming || one.language), ["json", "en"]);
  assert.match(asked.at(-1).system, /If the new line is English, give a natural German rendering/);
  // While English is being spoken each draft is checked, and an English one goes to the quick model.
  heardWith.length = 0; asked.length = 0;
  toName.push("english");
  const more = await translate("from=de-en&partial=1", { text: "Thank you too" });
  assert.equal(more.body.english, "Auf Deutsch: Thank you too");
  assert.deepEqual(heardWith.map((one) => one.naming || one.language), ["json", "de"]);
  assert.equal(asked[0].model, "claude-haiku-5-5");
  assert.deepEqual(asked[0].thinking, { type: "disabled" });
  // German again: Whisper's English is the translation, and nothing is asked of Claude.
  const back = await translate("from=de-en&partial=1", { text: "It was nothing" });
  assert.equal(back.body.english, "It was nothing");
  assert.equal(asked.length, 1);
  // A few words taken for Polish are one of the two all the same.
  heardWith.length = 0;
  toName.push("polish");
  toWeigh.push({ pl: 0.5, de: 0.3, en: 0.1 });
  const done = await translate("from=de-en", { text: "Gern geschehen." });
  assert.equal(done.body.heard, "Gern geschehen.");
  assert.deepEqual(heardWith.map((one) => one.naming || one.language), ["json", "verbose_json", "de"]);
  // The English line before it is not put in front of German: it would pull the writing towards English.
  assert.doesNotMatch(heardWith.at(-1).prompt, /Thank you/);
  await translate("from=de-en", { text: "Bis morgen." });
  assert.match(heardWith.at(-1).prompt, /Gern geschehen\./);
  // Another language chosen on the phone starts afresh.
  await translate("from=de", { text: "Tschüss." });
  assert.doesNotMatch(heardWith.at(-1).prompt, /Gern geschehen/);
  assert.doesNotMatch(asked.at(-1).messages[0].content, /Earlier lines/);
});

test("a draft overtaken while it waited is not listened to, and says so", async () => {
  heardWith.length = 0;
  toHear.push({ text: "one", wait: 300 }, { text: "three" });
  const send = () => fetch(`${base}/api/translate?from=de&partial=1`, { method: "POST", headers: { "content-type": "audio/wav" }, body: tone() }).then((reply) => reply.json());
  const first = send();
  await new Promise((resolve) => setTimeout(resolve, 80));
  const second = send();
  await new Promise((resolve) => setTimeout(resolve, 80));
  const third = send();
  assert.deepEqual(await first, { heard: "", english: "one" });
  assert.deepEqual(await second, { heard: "", english: "", overtaken: true });
  assert.deepEqual(await third, { heard: "", english: "three" });
  assert.equal(heardWith.length, 2);
});

test("the finished sentence is never dropped for a draft that came behind it", async () => {
  heardWith.length = 0;
  toHear.push({ text: "slow", wait: 250 }, { text: "Das ist fertig." }, { text: "next" });
  const send = (query) => fetch(`${base}/api/translate?${query}`, { method: "POST", headers: { "content-type": "audio/wav" }, body: tone() }).then((reply) => reply.json());
  const draft = send("from=de&partial=1");
  await new Promise((resolve) => setTimeout(resolve, 60));
  const final = send("from=de");
  await new Promise((resolve) => setTimeout(resolve, 60));
  const next = send("from=de&partial=1");
  assert.equal((await draft).english, "slow");
  assert.equal((await final).english, "In English: Das ist fertig.");
  assert.equal((await next).english, "next");
});

test("a sentence being translated is heard ahead of other recordings that are waiting", async () => {
  toHear.push({ text: "first", wait: 250 }, { text: "Zweiter Satz." }, { text: "third" });
  const plain = () => fetch(`${base}/api/transcribe`, { method: "POST", headers: { "content-type": "audio/wav" }, body: tone() }).then((reply) => reply.json());
  const first = plain();
  await new Promise((resolve) => setTimeout(resolve, 60));
  const waiting = plain();
  await new Promise((resolve) => setTimeout(resolve, 60));
  const sentence = fetch(`${base}/api/translate?from=de`, { method: "POST", headers: { "content-type": "audio/wav" }, body: tone() }).then((reply) => reply.json());
  assert.equal((await first).text, "first");
  assert.equal((await sentence).heard, "Zweiter Satz.");
  assert.equal((await waiting).text, "third");
});

test("the wearer's list of names coming back by itself was not said", async () => {
  const echo = await translate("from=de&partial=1", { text: "Annika, Kaiserslautern." });
  assert.deepEqual(echo.body, { heard: "", english: "" });
  const final = await translate("from=de", { text: "Annika, Kaiserslautern" });
  assert.deepEqual(final.body, { heard: "", english: "" });
});

test("the journal has how long each part took and none of the words", async () => {
  await translate("from=de", { text: "Geheimnisvoll gesprochen." });
  await new Promise((resolve) => setTimeout(resolve, 50));
  assert.match(output, /translate draft from=de 0\.5s peak=-?\d+dB heard=\d+ chars in \d+ms whisper=\d+ms\n/);
  assert.match(output, /translate final from=de 0\.5s peak=-?\d+dB heard=\d+ chars in \d+ms whisper=\d+ms claude=\d+ms\n/);
  assert.match(output, /translate draft from=de .* overtaken\n/);
  assert.match(output, /translate final from=de-en .* whisper=\d+ms claude=\d+ms\n/);
  for (const words of ["Geheimnisvoll", "lake", "Annika", "dinner", "Schlüssel"]) assert.doesNotMatch(output, new RegExp(words));
});
