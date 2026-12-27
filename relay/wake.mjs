// "Hey Claude, ..." said out loud during all-day listening: finds the question in what was heard.
//
// Speech recognition writes the name several ways, so the near-misses count too. A question cut in
// two by the end of a piece of audio is finished from the start of the next piece.

const CALL = /\b(?:hey|hay|hi|ok|okay)[\s,.!]+(?:claude|claud|clawd|clawed|cloud|clod|klaud|klod)\b[\s,.!?:;-]*/gi;
const WAIT_MS = 45000;
const MAX = 400;

const words = (text) => text.split(/\s+/).filter(Boolean).length;
const tidy = (text) => text.replace(/\s+/g, " ").trim().slice(0, MAX);

// `text` is one piece as transcribed; `waiting` is what the piece before left unfinished, or null.
// Returns the question to answer ("" if none) and what is left waiting for the next piece.
export function wake(text, waiting = null, now = Date.now()) {
  const heard = tidy(String(text || ""));
  let last = null;
  for (const match of heard.matchAll(CALL)) last = match;
  if (last) {
    const rest = tidy(heard.slice(last.index + last[0].length));
    // A few words and no end to the sentence: the rest is probably in the next piece.
    if (words(rest) < 3 || (words(rest) < 6 && !/[.?!]$/.test(rest))) return { question: "", waiting: { said: rest, at: now } };
    return { question: rest, waiting: null };
  }
  if (waiting && now - waiting.at <= WAIT_MS && heard) {
    const question = tidy(`${waiting.said} ${heard}`);
    return { question: words(question) >= 2 ? question : "", waiting: null };
  }
  return { question: "", waiting: null };
}
