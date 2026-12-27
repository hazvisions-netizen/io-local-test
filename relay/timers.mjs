// A timer asked for out loud: "set a timer for ten minutes", "timer 3 minutes pasta", "cancel the timer".
// Nothing here calls anyone or keeps anything: it is given the words and says what timer they ask for, so
// the phone, which runs the timer, can be told. Plain words only, so no question is taken for a timer.

export const TIMER_MAX = 86400; // seconds: a timer ends within a day
const LABEL_MAX = 24;

const ONES = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
  "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen"];
const TENS = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"];
const UNITS = new Map([
  ...["s", "sec", "secs", "second", "seconds"].map((word) => [word, 1]),
  ...["m", "min", "mins", "minute", "minutes"].map((word) => [word, 60]),
  ...["h", "hr", "hrs", "hour", "hours"].map((word) => [word, 3600]),
]);
// Words that say a timer is wanted, or join its parts, and so are not what it is for.
const FILLER = new Set(("set start create make put give me run begin add a an another the timer timers for of to on called " +
  "named labeled labelled my please now and with countdown new from in at it is that").split(" "));

// The words alone, lower case: "Set a 10-minute timer, please." is set a 10 minute timer please.
function wordsOf(said) {
  return String(said ?? "").toLowerCase().replace(/[’`]/g, "'")
    .replace(/(\d)([a-z])/g, "$1 $2").replace(/([a-z])(\d)/g, "$1 $2")
    .replace(/(\d),(?=\d{3}\b)/g, "$1")
    .replace(/[^a-z0-9.' ]+/g, " ").replace(/\.(?!\d)/g, " ").replace(/'s\b/g, "")
    .split(/\s+/).filter(Boolean);
}

// A number at `at`: [value, words taken], or null. Digits, "twenty five", "sixty", and "a"/"an" for one.
function numberAt(words, at) {
  const word = words[at];
  if (/^\d+(\.\d+)?$/.test(word)) return [Number(word), 1];
  if (word === "a" || word === "an") return [1, 1];
  const ones = ONES.indexOf(word);
  if (ones >= 0) return [ones, 1];
  const tens = TENS.indexOf(word);
  if (tens < 2) return null;
  const more = ONES.indexOf(words[at + 1]);
  return more >= 1 && more <= 9 ? [tens * 10 + more, 2] : [tens * 10, 1];
}

const andAHalf = (words, at) => words[at] === "and" && words[at + 1] === "a" && words[at + 2] === "half";

// One part of a length of time at `at`: [seconds, words taken], or null. "ten minutes", "half an hour",
// "a minute and a half", "two and a half hours", "a quarter of an hour".
function partAt(words, at) {
  const part = { half: 0.5, quarter: 0.25 }[words[at]];
  if (part) {
    let next = at + 1;
    if (words[next] === "of") next += 1;
    if (words[next] === "a" || words[next] === "an") next += 1;
    const unit = UNITS.get(words[next]);
    return unit ? [part * unit, next + 1 - at] : null;
  }
  const number = numberAt(words, at);
  if (!number) return null;
  let [value, taken] = number;
  // "a half hour", "a quarter of an hour".
  if ((words[at] === "a" || words[at] === "an") && (words[at + 1] === "half" || words[at + 1] === "quarter")) {
    const rest = partAt(words, at + 1);
    return rest ? [rest[0], rest[1] + 1] : null;
  }
  if (andAHalf(words, at + taken)) {
    value += 0.5;
    taken += 3;
  }
  const unit = UNITS.get(words[at + taken]);
  if (!unit) return null;
  taken += 1;
  if (andAHalf(words, at + taken)) {
    value += 0.5;
    taken += 3;
  }
  return [value * unit, taken];
}

// The first length of time in the words: { seconds, from, to } with the words it took, or null.
function lengthIn(words) {
  for (let from = 0; from < words.length; from++) {
    let part = partAt(words, from);
    if (!part) continue;
    let seconds = 0;
    let to = from;
    while (part) {
      seconds += part[0];
      to += part[1];
      const joined = words[to] === "and" ? 1 : 0;
      part = partAt(words, to + joined);
      if (part) to += joined;
    }
    return { seconds: Math.round(seconds), from, to };
  }
  return null;
}

// "10 minutes", "1 hour 30 minutes", "1 minute 30 seconds", as it is said back.
export function lengthSaid(seconds) {
  const parts = [[Math.floor(seconds / 3600), "hour"], [Math.floor(seconds / 60) % 60, "minute"], [seconds % 60, "second"]];
  return parts.filter(([count]) => count > 0).map(([count, unit]) => `${count} ${unit}${count === 1 ? "" : "s"}`).join(" ");
}

const labelOf = (words) => words.filter((word) => !FILLER.has(word)).join(" ").slice(0, LABEL_MAX).trim();
const named = (label) => (label ? label[0].toUpperCase() + label.slice(1) + " timer" : "Timer");

// What timer the words ask for, or null when they ask for none. One of:
//   { answer, timer: { seconds, label } }   start one; `label` is what it is for, or ""
//   { answer, timer: { cancel: true, label, all } }   stop the one called `label`, every one, or the only one
//   { answer }   a timer was asked for but not one that can be set; the answer says why
export function timerSaid(said) {
  let words = wordsOf(said);
  // "Hey", "please", "can you": the same openings a thing to keep may have.
  while (["hey", "ok", "okay", "so", "and", "um", "uh", "please"].includes(words[0])) words = words.slice(1);
  if (["can", "could", "would", "will"].includes(words[0]) && words[1] === "you") words = words.slice(2);
  if (words[0] === "please") words = words.slice(1);
  const timer = words.findIndex((word) => word === "timer" || word === "timers");
  if (timer < 0) return null;

  if (["cancel", "stop", "clear", "delete", "remove", "end", "kill", "dismiss"].includes(words[0])) {
    const all = words[timer] === "timers" || words.slice(1, timer).some((word) => word === "all" || word === "every");
    const label = all ? "" : labelOf(words.slice(1).filter((word) => word !== "all"));
    return { answer: all ? "Timers cancelled." : `${named(label)} cancelled.`, timer: { cancel: true, label, all } };
  }

  const length = lengthIn(words);
  // Told to set one, or the words begin with the timer itself: "timer 3 minutes", "ten minute timer".
  const telling = ["set", "start", "create", "make", "put", "give", "run", "begin", "add", "new"].includes(words[0]) ||
    timer === 0 || (length && length.from === 0 && length.to >= timer - 1) || (words[0] === "another" && timer <= 2);
  if (!telling) return null;
  if (!length) return { answer: "For how long? Say: set a timer for ten minutes." };
  if (length.seconds < 1 || length.seconds >= TIMER_MAX) return { answer: "A timer can run for up to a day." };
  const label = labelOf([...words.slice(0, length.from), ...words.slice(length.to)]);
  return { answer: `${named(label)} set for ${lengthSaid(length.seconds)}.`, timer: { seconds: length.seconds, label } };
}
