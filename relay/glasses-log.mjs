// The glasses' log, made readable. Firmware built with the feature log-codes does not hold the
// words of its log: a line is
//
//   ~ k3f2ab 01f3 value \x1f value 9c04        (without the spaces)
//
// that is the build's six letters, the line's code, its values and a sum over code and values
// (io-local/firmware/crates/io-local-hal/src/uart.rs, write_coded). Each build writes a file with
// its words, log-words/<six letters>.json (io-local/tools/log_words.py). A line is put together
// only from the file of its own build and only if its sum and its number of values are right.
// Any other coded line is shown as codes, marked as such. Lines of plain text pass untouched.
import fs from "node:fs";
import path from "node:path";

const LINE = /^~([a-z0-9]{6})([0-9a-f]{4})([^]*)([0-9a-f]{4})$/;
const PART = "\x1f";
const NEW_LINE = /\x1e/g;

// Everything is done on bytes, held as latin1: a log cut inside a character stays as it was.
const bytes = (text) => Buffer.from(text, "utf8").toString("latin1");

function sum(text) {
  let sum = 0;
  for (let i = 0; i < text.length; i++) sum = (Math.imul(sum, 31) + text.charCodeAt(i)) & 0xffff;
  return sum;
}

/// `wordsOf(id)` gives a build's lines, `{ "01f3": ["text ", " text"] }`, or null.
export function expandLog(log, wordsOf) {
  const known = new Map();
  const lines = Buffer.from(log).toString("latin1").split("\n").map((line) => {
    if (line[0] !== "~") return line;
    const [, id, code, body, check] = LINE.exec(line) || [];
    if (!id) return line;
    const shown = (why) => `[${why}] ~${id} ${code} ${body}`.replaceAll(PART, " | ").replace(NEW_LINE, " / ").trimEnd();
    if (sum(code + body) !== parseInt(check, 16)) return shown("log code, damaged");
    if (!known.has(id)) known.set(id, wordsOf(id));
    const words = known.get(id);
    if (!words) return shown("log code, no words for this build");
    const pieces = Object.hasOwn(words, code) ? words[code] : null;
    const values = pieces?.length === 1 && !body ? [] : body.split(PART);
    if (pieces?.length !== values.length + 1) return shown("log code, not in this build's words");
    return pieces.map((piece, i) => bytes(piece) + (i < values.length ? values[i].replace(NEW_LINE, "\n") : "")).join("");
  });
  return Buffer.from(lines.join("\n"), "latin1");
}

/// The builds that wrote a log's coded lines, by their six letters (undamaged lines only), and the
/// versions it names itself by in the plain line of each start, newest first.
export function buildsIn(log) {
  const ids = new Set(), versions = new Set();
  for (const line of Buffer.from(log).toString("latin1").split("\n")) {
    const [, id, code, body, check] = LINE.exec(line) || [];
    if (id && sum(code + body) === parseInt(check, 16)) ids.add(id);
    const named = /\[SAFETY\] os=(io-local \d{6}\.\d{4}) /.exec(line);
    if (named) versions.add(named[1]);
  }
  return { ids: [...ids], versions: [...versions].reverse() };
}

/// Whether `table` is a file of words, and of the build `id`.
export function isWords(table, id) {
  return table?.id === id && !!table.lines && typeof table.lines === "object";
}

/// Reads a build's words from the first of `folders` that has them.
export function wordsIn(folders) {
  return (id) => {
    for (const folder of folders) {
      try {
        const table = JSON.parse(fs.readFileSync(path.join(folder, `${id}.json`), "utf8"));
        if (isWords(table, id)) return table.lines;
      } catch { /* not there, or not whole: the next */ }
    }
    return null;
  };
}

/// Copies the words of the builds in `from` to `to`, so that they outlive the build folder: the
/// glasses may run a build for longer than it is kept here. The newest `most` stay.
export function keepWords(from, to, most = 60) {
  const age = (folder) => (name) => fs.statSync(path.join(folder, name)).mtimeMs;
  const newest = (folder) => {
    try {
      const names = fs.readdirSync(folder).filter((name) => /^[a-z0-9]{6}\.json$/.test(name));
      return names.sort((a, b) => age(folder)(b) - age(folder)(a));
    } catch { return []; }
  };
  const names = newest(from).slice(0, most);
  for (const name of names) {
    const target = path.join(to, name);
    if (fs.existsSync(target)) continue;
    fs.mkdirSync(to, { recursive: true, mode: 0o700 });
    // Whole or not at all, and as old as it is.
    fs.copyFileSync(path.join(from, name), `${target}.part`);
    const made = fs.statSync(path.join(from, name)).mtime;
    fs.utimesSync(`${target}.part`, made, made);
    fs.renameSync(`${target}.part`, target);
  }
  for (const old of newest(to).slice(most)) fs.rmSync(path.join(to, old), { force: true });
}
