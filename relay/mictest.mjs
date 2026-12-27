// A microphone test from the glasses, kept on this desktop.
//
// Orange records a few seconds from its microphone; Lens fetches the clip over Bluetooth and posts it here as
// it came: 16-bit little-endian mono samples, with the rate the glasses measured. Here it becomes a WAV file
// and, beside it, a small JSON file that says how loud it was and what the speech server made of it.
//
// The clip is the wearer's own voice. Both files are written 0600 in a 0700 folder; the words go into the JSON
// file and nowhere else: not into the journal, and not back to the phone, which is told how many there were.

import fs from "node:fs";
import path from "node:path";

/** The most a clip may be: about a minute at 16 kHz. */
export const MAX_BYTES = 2 * 1024 * 1024;
/** What the speech server listens at. */
export const SPEECH_RATE = 16000;
/** How far from 16 kHz a clip may be and still be given to the speech server as it is: a fifth of a percent. */
export const NEAR = 0.002;
const MIN_RATE = 4000, MAX_RATE = 96000;

const refuse = (status, message) => Object.assign(new Error(message), { status });

/**
 * What the phone sent, checked. `mrate` is the measured rate in millihertz, `how` is 1 for the reader timed by
 * interrupts (no gaps), 2 for the polled one (may have gaps), 0 when the phone did not say. `pin` is which of
 * a test's two clips this is: "found", the microphones' regulator pin as the glasses found it, or "high", the
 * pin driven high; anything else is not kept.
 *
 * `how` "stream" is not a test clip: it is a minute of what the glasses heard while listening, as the phone
 * gave it to its sentence finder, with silence where the glasses recorded nothing. `gaps` then says where
 * that silence is: "start+length" pairs in milliseconds, separated by commas.
 *
 * `pair` (0 to 4) is a two-channel test clip: the samples of the left pickup and of a second one in turn
 * (0 the left one again, 1 front, 2 the bone-conduction one, 3 right, 4 right 2), and `mrate` is then the
 * rate of the two together. `who` says who was asked to talk meanwhile: "wearer" or "other".
 */
export const PAIRS = ["left twice", "left+front", "left+VPU", "left+right", "left+right 2"];

export function checkRequest({ body, mrate, how, version, pin, gaps, pair, who }) {
  if (!Buffer.isBuffer(body) || !body.length) throw refuse(400, "No samples.");
  if (body.length > MAX_BYTES) throw refuse(413, "That is too large.");
  if (body.length % 2) throw refuse(400, "The clip is not whole 16-bit samples.");
  const millihertz = Number(mrate);
  if (!/^\d{1,9}$/.test(String(mrate ?? "")) || millihertz < MIN_RATE * 1000 || millihertz > MAX_RATE * 1000) {
    throw refuse(400, "That is not a rate a microphone runs at.");
  }
  const two = pair !== null && pair !== undefined && pair !== "";
  if (two && !/^[0-4]$/.test(String(pair))) throw refuse(400, "That is not a pair of microphones.");
  if (two && body.length % 4) throw refuse(400, "The clip is not whole pairs of samples.");
  const said = how === null || how === undefined || how === "" ? "0" : String(how);
  const stream = said === "stream";
  if (!stream && !/^[012]$/.test(said)) throw refuse(400, "How the clip was read is 1 or 2.");
  const silent = [];
  if (stream && gaps) {
    if (String(gaps).length > 8000 || !/^\d{1,6}\+\d{1,6}(,\d{1,6}\+\d{1,6})*$/.test(String(gaps))) throw refuse(400, "Where the silence is could not be read.");
    for (const pair of String(gaps).split(",")) {
      const [atMs, ms] = pair.split("+").map(Number);
      silent.push({ atMs, ms });
    }
  }
  // A firmware name as the glasses give it: printable, and short.
  const name = String(version ?? "").replace(/[^\x20-\x7e]/g, "").trim().slice(0, 80);
  return {
    samples: body, mrate: millihertz, rate: millihertz / 1000, how: stream ? "stream" : Number(said), version: name || null,
    pin: pin === "found" || pin === "high" ? pin : null,
    ...(stream ? { gaps: silent } : {}),
    ...(two && !stream ? { pair: Number(pair), who: who === "wearer" || who === "other" ? who : null } : {}),
  };
}

/** A WAV file of these 16-bit mono samples. Its header takes a whole number of samples a second. */
export function wavFile(samples, rate) {
  const header = Buffer.alloc(44);
  const whole = Math.round(rate);
  header.write("RIFF", 0, "latin1");
  header.writeUInt32LE(36 + samples.length, 4);
  header.write("WAVEfmt ", 8, "latin1");
  header.writeUInt32LE(16, 16);
  header.writeUInt16LE(1, 20);
  header.writeUInt16LE(1, 22);
  header.writeUInt32LE(whole, 24);
  header.writeUInt32LE(whole * 2, 28);
  header.writeUInt16LE(2, 32);
  header.writeUInt16LE(16, 34);
  header.write("data", 36, "latin1");
  header.writeUInt32LE(samples.length, 40);
  return Buffer.concat([header, samples]);
}

/** The same sound at another rate, each new sample taken on the line between the two it falls between. */
export function resample(samples, from, to = SPEECH_RATE) {
  const count = samples.length >> 1;
  const wanted = Math.round(count * to / from);
  const out = Buffer.alloc(wanted * 2);
  for (let i = 0; i < wanted; i++) {
    const at = i * from / to;
    const first = Math.min(Math.floor(at), count - 1);
    const second = Math.min(first + 1, count - 1);
    const a = samples.readInt16LE(first * 2), b = samples.readInt16LE(second * 2);
    out.writeInt16LE(Math.max(-32768, Math.min(32767, Math.round(a + (b - a) * (at - first)))), i * 2);
  }
  return out;
}

/** Whether a clip at this rate can go to the speech server without being resampled. */
export function nearSpeechRate(rate) {
  return Math.abs(rate - SPEECH_RATE) <= SPEECH_RATE * NEAR;
}

const round = (value, places) => Number(value.toFixed(places));

/** How loud the clip was: nothing here says what was in it. */
export function levels(samples, rate) {
  const count = samples.length >> 1;
  const window = Math.max(1, Math.round(rate / 2));
  let min = 32767, max = -32768, sum = 0, squares = 0, rails = 0, crossings = 0;
  let before = 0, part = 0, partCount = 0;
  const halves = [];
  for (let i = 0; i < count; i++) {
    const value = samples.readInt16LE(i * 2);
    if (value < min) min = value;
    if (value > max) max = value;
    sum += value;
    squares += value * value;
    if (value >= 32767 || value <= -32768) rails++;
    if (i > 0 && (value < 0) !== (before < 0)) crossings++;
    before = value;
    part += value * value;
    if (++partCount === window) {
      halves.push(round(Math.sqrt(part / partCount), 1));
      part = 0;
      partCount = 0;
    }
  }
  if (partCount) halves.push(round(Math.sqrt(part / partCount), 1));
  const rms = count ? Math.sqrt(squares / count) : 0;
  return {
    samples: count,
    seconds: round(count / rate, 3),
    min: count ? min : 0,
    max: count ? max : 0,
    mean: count ? round(sum / count, 2) : 0,
    rms: round(rms, 1),
    // Against the loudest a sample can be; null for silence.
    rmsDb: rms > 0 ? round(20 * Math.log10(rms / 32768), 1) : null,
    rmsPerHalfSecond: halves,
    atRails: count ? round(rails / count, 6) : 0,
    zeroCrossings: crossings,
  };
}

/** How loud each second was: its RMS and its largest sample. A second of nothing but silence reads 0 and 0. */
export function perSecond(samples, rate) {
  const count = samples.length >> 1;
  const window = Math.max(1, Math.round(rate));
  const out = [];
  for (let at = 0; at < count; at += window) {
    const end = Math.min(count, at + window);
    let squares = 0, peak = 0;
    for (let i = at; i < end; i++) {
      const value = samples.readInt16LE(i * 2);
      squares += value * value;
      if (Math.abs(value) > peak) peak = Math.abs(value);
    }
    out.push({ rms: round(Math.sqrt(squares / (end - at)), 1), peak });
  }
  return out;
}

/** A microphone starts with a thump: this much of a clip is left out of what is listened to and measured. */
export const SKIP_MS = 100;
/** A clip shorter than this is taken whole. */
const SKIP_FROM_SECONDS = 0.5;

/** The clip without its start, and how many milliseconds that was: 0 for one too short to cut. */
export function afterStart(samples, rate) {
  if ((samples.length >> 1) / rate < SKIP_FROM_SECONDS) return { samples, skippedMs: 0 };
  return { samples: samples.subarray(2 * Math.round(rate * SKIP_MS / 1000)), skippedMs: SKIP_MS };
}

/** One channel of a clip that holds two in turn, as a clip of its own. */
export function channel(samples, which) {
  const count = samples.length >> 2;
  const out = Buffer.alloc(count * 2);
  for (let i = 0; i < count; i++) samples.copy(out, i * 2, i * 4 + which * 2, i * 4 + which * 2 + 2);
  return out;
}

const floats = (samples) => {
  const out = new Float64Array(samples.length >> 1);
  let sum = 0;
  for (let i = 0; i < out.length; i++) sum += out[i] = samples.readInt16LE(i * 2);
  const mean = out.length ? sum / out.length : 0;
  for (let i = 0; i < out.length; i++) out[i] -= mean;
  return out;
};

/** What is between 100 and 1000 Hz, roughly: two one-pole filters each way. */
function lowBand(x, rate) {
  const up = Math.exp(-2 * Math.PI * 100 / rate), down = 1 - Math.exp(-2 * Math.PI * 1000 / rate);
  let out = x;
  for (let pass = 0; pass < 2; pass++) {
    const high = new Float64Array(out.length);
    for (let i = 1; i < out.length; i++) high[i] = up * (high[i - 1] + out[i] - out[i - 1]);
    const low = new Float64Array(out.length);
    for (let i = 1; i < out.length; i++) low[i] = low[i - 1] + down * (high[i] - low[i - 1]);
    out = low;
  }
  return out;
}

/** How alike two signals are at their best lag within `reach` samples, and that lag to a tenth of a sample
 *  (above zero: the second is later). `null` for both when either is flat. */
function alike(a, b, reach) {
  const n = Math.min(a.length, b.length);
  let aa = 0, bb = 0;
  for (let i = reach; i < n - reach; i++) { aa += a[i] * a[i]; bb += b[i] * b[i]; }
  if (!(aa > 0) || !(bb > 0)) return { alike: null, lag: null };
  const at = [];
  for (let lag = -reach; lag <= reach; lag++) {
    let sum = 0;
    for (let i = reach; i < n - reach; i++) sum += a[i] * b[i + lag];
    at.push(sum / Math.sqrt(aa * bb));
  }
  let best = 0;
  for (let i = 1; i < at.length; i++) if (at[i] > at[best]) best = i;
  let lag = best - reach;
  // A parabola through the peak and its neighbours.
  if (best > 0 && best < at.length - 1) {
    const bend = at[best - 1] - 2 * at[best] + at[best + 1];
    if (bend < 0) lag += 0.5 * (at[best - 1] - at[best + 1]) / bend;
  }
  return { alike: round(at[best], 3), lag: round(lag, 1) };
}

/** Two channels set beside each other: nothing here says what was in them. */
export function pairStats(first, second, rate) {
  const a = floats(first), b = floats(second);
  const whole = alike(a, b, 16);
  const low = alike(lowBand(a, rate), lowBand(b, rate), 16);
  // How the loudness of each goes up and down, 20 ms at a time.
  const step = Math.max(1, Math.round(rate / 50));
  const track = (x) => {
    const out = new Float64Array(Math.floor(x.length / step));
    let sum = 0;
    for (let i = 0; i < out.length; i++) {
      let squares = 0;
      for (let j = 0; j < step; j++) squares += x[i * step + j] ** 2;
      sum += out[i] = Math.sqrt(squares / step);
    }
    for (let i = 0; i < out.length; i++) out[i] -= out.length ? sum / out.length : 0;
    return out;
  };
  const rms = (x) => Math.sqrt(x.reduce((sum, value) => sum + value * value, 0) / Math.max(1, x.length));
  const [loudA, loudB] = [rms(a), rms(b)];
  return {
    alike: whole.alike, lag: whole.lag, alikeLow: low.alike, lagLow: low.lag,
    loudnessAlike: alike(track(a), track(b), 0).alike,
    // The second against the first; null if either is silent.
    levelDb: loudA > 0 && loudB > 0 ? round(20 * Math.log10(loudB / loudA), 1) : null,
  };
}

export function wordCount(text) {
  return String(text || "").trim().split(/\s+/).filter(Boolean).length;
}

/**
 * Where microphone tests are kept. `transcribe` is the relay's own: given a 16 kHz WAV it resolves to the words,
 * "" when nobody speaks in it, and rejects when the speech server cannot be asked.
 */
export function micTestDesk({ dataDir, transcribe, now = () => new Date() }) {
  const folder = path.join(dataDir, "mic-tests");

  /** A name nothing else has: the time, and a number after it if two came in the same millisecond. */
  function fresh() {
    fs.mkdirSync(folder, { recursive: true, mode: 0o700 });
    fs.chmodSync(folder, 0o700);
    const stamp = now().toISOString().replace(/[:.]/g, "-");
    for (let n = 0; ; n++) {
      const name = n ? `${stamp}-${n}` : stamp;
      if (!fs.existsSync(path.join(folder, name + ".wav")) && !fs.existsSync(path.join(folder, name + ".json"))) return name;
    }
  }

  return {
    folder,
    /** Keeps one clip and says what became of it. `request` is what `checkRequest` takes. */
    async save(request) {
      const checked = checkRequest(request);
      if (checked.pair !== undefined) return this.savePair(checked);
      const { samples, mrate, rate, how, version, pin, gaps } = checked;
      const stream = how === "stream";
      const time = now().toISOString();
      const name = fresh();
      // The file says the rate the glasses measured, so it plays at the speed it was spoken.
      fs.writeFileSync(path.join(folder, name + ".wav"), wavFile(samples, rate), { mode: 0o600, flag: "wx" });
      const whole = levels(samples, rate);
      // The file is the whole clip; what is measured and listened to starts after the microphone's start.
      // A minute of listening has no start to leave out: the glasses silence their own.
      const { samples: settled, skippedMs } = stream ? { samples, skippedMs: 0 } : afterStart(samples, rate);
      const loud = skippedMs ? levels(settled, rate) : whole;
      const resampled = !nearSpeechRate(rate);
      let transcript = "", transcribed = true, note = null;
      try {
        transcript = String(await transcribe(wavFile(resampled ? resample(settled, rate) : settled, SPEECH_RATE)) || "").trim();
      } catch (error) {
        transcribed = false;
        note = error?.status ? String(error.message) : "The desktop could not transcribe it.";
      }
      const words = wordCount(transcript);
      const record = {
        time, file: name + ".wav", seconds: whole.seconds, rate, mrate, how, version, pin, resampled,
        skippedMs, levels: loud, levelsWhole: whole,
        ...(stream ? { perSecond: perSecond(samples, rate), gaps, silentMs: gaps.reduce((sum, gap) => sum + gap.ms, 0) } : {}),
        transcribed, ...(note ? { note } : {}), transcript, words,
      };
      fs.writeFileSync(path.join(folder, name + ".json"), JSON.stringify(record, null, 2) + "\n", { mode: 0o600, flag: "wx" });
      // How long, how it was read and how many words; never the words.
      console.log(`mic test: ${whole.seconds.toFixed(1)}s at ${rate} Hz how=${how} pin=${pin ?? "-"} rms=${loud.rms} words=${transcribed ? words : "untranscribed"}`);
      return {
        ok: true, seconds: whole.seconds, rate, how, pin, words, speech: words > 0, file: name + ".wav",
        transcribed, ...(note ? { note } : {}),
      };
    },
    /** Keeps a two-channel clip as two files and says how each was and what they have to do with each other. */
    async savePair({ samples, mrate, how, version, pair, who }) {
      // The glasses measured the two together.
      const rate = mrate / 2000;
      const time = now().toISOString();
      const name = fresh();
      const channels = [];
      const settled = [];
      let note = null;
      for (const which of [0, 1]) {
        const one = channel(samples, which);
        const file = `${name}-${which}.wav`;
        fs.writeFileSync(path.join(folder, file), wavFile(one, rate), { mode: 0o600, flag: "wx" });
        const { samples: after, skippedMs } = afterStart(one, rate);
        settled.push(after);
        let transcript = "", transcribed = true;
        try {
          transcript = String(await transcribe(wavFile(nearSpeechRate(rate) ? after : resample(after, rate), SPEECH_RATE)) || "").trim();
        } catch (error) {
          transcribed = false;
          note = error?.status ? String(error.message) : "The desktop could not transcribe it.";
        }
        channels.push({ file, skippedMs, levels: levels(after, rate), transcribed, transcript, words: wordCount(transcript) });
      }
      const between = pairStats(settled[0], settled[1], rate);
      const record = { time, pair, name: PAIRS[pair], who, rate, mrate, how, version, seconds: channels[0].levels.seconds, between, channels, ...(note ? { note } : {}) };
      fs.writeFileSync(path.join(folder, name + ".json"), JSON.stringify(record, null, 2) + "\n", { mode: 0o600, flag: "wx" });
      // Levels and how many words; never the words.
      console.log(`mic pair test: ${PAIRS[pair]} who=${who ?? "-"} rms=${channels[0].levels.rms}/${channels[1].levels.rms} alike=${between.alike} lag=${between.lag} words=${channels.map((c) => c.transcribed ? c.words : "untranscribed").join("/")}`);
      return {
        ok: true, pair, who, seconds: record.seconds, rate, how,
        channels: channels.map((c) => ({ rms: c.levels.rms, rmsDb: c.levels.rmsDb, atRails: c.levels.atRails, words: c.words, transcribed: c.transcribed })),
        ...between, files: channels.map((c) => c.file), ...(note ? { note } : {}),
      };
    },
  };
}
