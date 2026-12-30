// Moments the wearer marked: two taps on the glasses, or "Hey Claude, mark that" and "Hey Claude, note: ...".
//
// Only the time is kept, and the words of a note. What was being said is looked up in the transcripts each
// time it is shown: so sound that arrives late still finds its mark, and a recording that is deleted takes
// its words with it. Nothing is ever shown on the lens or sent to the phone on account of a mark.
import crypto from "node:crypto";
import fs from "node:fs";
import { recordedAt } from "./late.mjs";
import { rules } from "./shared.mjs";

export const { markSaid, markedAt } = rules;

// The moment is what was said in the two minutes before the mark. A piece of a recorded meeting carries the time it
// arrived, up to some twenty seconds after its first words were said, so what comes just after belongs to it too.
export const BEFORE_MS = 2 * 60000;
export const AFTER_MS = 20000;
// Two taps cannot be made again sooner than this: it is the same mark, sent twice.
const SAME_MS = 2000;
export const MAX_MARKS = 5000;
const PASSAGE_MAX = 1200;
const CLOCK = (at) => new Date(at).toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit" });

const ID = /^[A-Za-z0-9-]{1,40}$/;
const tidy = (value, max) => String(value ?? "").replace(/[\x00-\x1f\x7f]+/g, " ").replace(/\s+/g, " ").trim().slice(0, max);

/** The list in one file. `now` is for the tests. */
export class Marks {
  constructor(file) {
    this.file = file;
    try {
      const kept = JSON.parse(fs.readFileSync(file, "utf8"));
      this.list = Array.isArray(kept) ? kept.filter((mark) => mark && ID.test(mark.id) && Number.isFinite(Date.parse(mark.at))) : [];
    } catch (error) {
      if (error.code !== "ENOENT") console.error("marks: could not read what was kept:", error.message);
      this.list = [];
    }
  }

  #save() {
    fs.writeFileSync(this.file + ".tmp", JSON.stringify(this.list, null, 1), { mode: 0o600 });
    fs.renameSync(this.file + ".tmp", this.file);
  }

  /** Adds one, or gives back the one there is already. Throws nothing: `null` for a time not to be believed. */
  add({ id, at, from = "tap", note = "" }, now = Date.now()) {
    const time = recordedAt(at, now);
    if (!time) return null;
    const source = from === "voice" ? "voice" : "tap";
    const same = this.list.find((mark) => mark.id === id ||
      (source === "tap" && mark.from === "tap" && Math.abs(Date.parse(mark.at) - Date.parse(time)) <= SAME_MS));
    if (same) return { mark: same, added: false };
    const words = tidy(note, 300);
    const mark = { id: ID.test(id ?? "") ? id : crypto.randomUUID(), at: time, from: source, ...(words ? { note: words } : {}) };
    this.list = [...this.list, mark].sort((a, b) => Date.parse(a.at) - Date.parse(b.at)).slice(-MAX_MARKS);
    this.#save();
    return { mark, added: true };
  }

  remove(id) {
    const left = this.list.filter((mark) => mark.id !== id);
    if (left.length === this.list.length) return false;
    this.list = left;
    this.#save();
    return true;
  }

  /** Those between two moments, both included. */
  between(from, to) {
    return this.list.filter((mark) => Date.parse(mark.at) >= from && Date.parse(mark.at) <= to);
  }
}

/**
 * What was being said at a mark: `{ at, text }` of each line, oldest first, the newest kept when there is
 * more than fits, and without the marking itself. `lines` are `{ at, text, said }`: `text` as heard, `said` with the
 * name before it.
 */
export function passage(mark, lines, phrase) {
  const time = Date.parse(mark.at);
  const near = lines.flatMap((line) => {
    const at = Date.parse(line.at);
    if (!line.text || !(at >= time - BEFORE_MS && at <= time + AFTER_MS)) return [];
    const text = rules.withoutMark(line.text, phrase);
    const name = line.said?.endsWith(line.text) ? line.said.slice(0, -line.text.length) : "";
    return text ? [{ at: line.at, text: name + text }] : [];
  });
  const kept = [];
  let room = PASSAGE_MAX;
  for (const line of near.reverse()) {
    const { text } = line;
    if (kept.length && text.length > room) break;
    kept.unshift({ at: line.at, text: text.length > PASSAGE_MAX ? "…" + text.slice(-PASSAGE_MAX) : text });
    room -= text.length;
  }
  return kept;
}

// The last of a passage, on one line and with nothing in it that Markdown would take for its own.
function quoted(lines, max = 280) {
  const whole = lines.map((line) => line.text).join(" ").replace(/\s+/g, " ").replace(/[*_`#<>[\]]/g, "").trim();
  if (whole.length <= max) return whole;
  const cut = whole.slice(-max);
  return "…" + cut.slice(cut.indexOf(" ") + 1);
}

/** One mark on one line, for a write-up or a question about the day. */
export function markLine({ at, note, passage: lines = [] }) {
  const words = quoted(lines);
  return [CLOCK(at), note ? tidy(note, 300).replace(/[*_`#<>[\]]/g, "") : "", words ? `“${words}”` : note ? "" : "nothing was heard then"].filter(Boolean).join(" · ");
}

/** For whoever writes a meeting up: empty when nothing was marked, so the request is then what it always was. */
export function markHint(marks) {
  if (!marks.length) return "";
  return "\n\nThe wearer marked these moments as mattering; make sure the write-up covers what was being said at each:\n" +
    marks.map((mark) => "- " + markLine(mark)).join("\n");
}

const SECTION = /\n*^## Marked[ \t]*\n[\s\S]*?(?=^## |(?![\s\S]))/m;

/** A write-up with its "Marked" section put in, put right, or taken out when nothing is marked any more. */
export function withMarked(summary, marks) {
  const text = String(summary ?? "").replace(SECTION, "\n\n").trimEnd();
  if (!marks.length || !text) return SECTION.test(String(summary ?? "")) ? text : String(summary ?? "");
  return `${text}\n\n## Marked\n${marks.map((mark) => "- " + markLine(mark)).join("\n")}`;
}


