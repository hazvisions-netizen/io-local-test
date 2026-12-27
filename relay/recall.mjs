// Looking back through what was heard, for a question the wearer asks about their own past. Nothing here reads
// a file or calls anyone: it is given days, lines and words and says what to hand Claude, so it can be tested
// with made-up days.

export const ANSWER_MAX = 240; // bytes: the glasses' lastAnswer field holds this many

const time = (date) => date.toLocaleTimeString("en-US", { hour: "numeric", minute: "2-digit" });
const midnight = (value) => new Date(value).setHours(0, 0, 0, 0);
const daysApart = (a, b) => Math.round((midnight(a) - midnight(b)) / 86400000);

// When something was said, short enough to end an answer with: "Tue 2:14 PM" within the last week, and
// "Dec 12 2:14 PM" before that, where a weekday alone would no longer say which.
export function shortWhen(iso, now = Date.now()) {
  const at = new Date(iso);
  const ago = daysApart(now, at);
  const day = ago >= 0 && ago < 7
    ? at.toLocaleDateString("en-US", { weekday: "short" })
    : at.toLocaleDateString("en-US", { month: "short", day: "numeric" });
  return `${day} ${time(at)}`;
}

// When something falls due, as the confirmation says it: "today 4:00 PM", "tomorrow 9:00 AM", "Fri 9:00 AM".
export function dueSaid(iso, now = Date.now()) {
  const at = new Date(iso);
  const ahead = daysApart(at, now);
  const day = ahead === 0 ? "today" : ahead === 1 ? "tomorrow"
    : ahead > 1 && ahead < 7 ? at.toLocaleDateString("en-US", { weekday: "short" })
    : at.toLocaleDateString("en-US", { month: "short", day: "numeric" });
  return `${day} ${time(at)}`;
}

// The time and the days around it, written out, so nobody has to work out which date "Tuesday" was.
export function nowWords(now = new Date()) {
  const day = (offset) => {
    const d = new Date(now);
    d.setDate(d.getDate() + offset);
    const iso = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
    return `${d.toLocaleDateString("en-US", { weekday: "short" })} ${iso}`;
  };
  const days = (offsets) => offsets.map(day).join(", ");
  return `It is ${time(now)} on ${day(0)}, local time. The days before: ${days([-1, -2, -3, -4, -5, -6, -7])}. ` +
    `The days ahead: ${days([1, 2, 3, 4, 5, 6, 7])}.`;
}

// Whether the wearer plainly told it to keep something, as against asking something. Only these openings
// count, so a question is never put on the list by accident: "remember when we ...?" is a question.
export function isCapture(said) {
  let text = String(said ?? "").trim().toLowerCase().replace(/[’`]/g, "'");
  const polite = /^(?:(?:hey|ok|okay|so|and|um|uh|please)[,.]?\s+)*(?:(?:can|could|would|will) you\s+(?:please\s+)?|i need you to\s+|i want you to\s+)?(?:please\s+)?/.exec(text)[0];
  const asked = /\b(?:can|could|would|will) you\b/.test(polite);
  text = text.slice(polite.length);
  if (text.endsWith("?") && !asked) return false;
  if (/^remember\b/.test(text)) {
    return !/^remember[,:]?\s+(?:when|what|who|whom|whose|where|why|how|if|whether|which|the time|that time|the day|that day|the last time)\b/.test(text) &&
      /^remember[,:]?\s+\S/.test(text);
  }
  return /^(?:note|make a note|take a note|note down|jot down|write down)\b[,:]?\s+\S/.test(text) ||
    /^remind me\b/.test(text) ||
    /^don't let me forget\b/.test(text) ||
    /^(?:set|create|make|add) (?:a |an |me a )?(?:reminder|to-?do|to do|task)\b/.test(text) ||
    /^(?:add|put)\b.+\b(?:to|on|onto) (?:my|the) (?:to-?do |to do |task )?list\b/.test(text) ||
    /^(?:to-?do|to do|new to-?do|new task)\b[,:]?\s+\S/.test(text);
}

// Claude now and then thinks aloud inside a pair of tags before it answers. That is not for the lens: what is
// between a pair of tags goes, and so does a tag left standing alone at the start.
export function withoutAsides(text) {
  return String(text ?? "")
    .replace(/<([a-z][\w-]*)>[\s\S]*?<\/\1>/gi, " ")
    .replace(/^\s*<\/?[a-z][\w-]*>/i, "")
    .trim();
}

// An answer that fits the glasses: at most `max` bytes, cut at a word, keeping the "(Tue 2:14 PM)" it ends with.
export function fitAnswer(text, max = ANSWER_MAX) {
  const whole = String(text ?? "").replace(/\s+/g, " ").trim();
  if (Buffer.byteLength(whole) <= max) return whole;
  const tail = /\s*(\([^()]{3,24}\))$/.exec(whole);
  const end = tail ? " " + tail[1] : "";
  const body = tail ? whole.slice(0, tail.index) : whole;
  const room = max - Buffer.byteLength(end) - 3;
  let kept = "";
  let size = 0;
  for (const character of body) {
    const next = Buffer.byteLength(character);
    if (size + next > room) break;
    kept += character;
    size += next;
  }
  const word = kept.lastIndexOf(" ");
  return (word > room / 2 ? kept.slice(0, word) : kept).replace(/[\s,;:.]+$/, "") + "…" + end;
}

const STOP = new Set(("a an and are as at be but by did do does for from had has have he her him his how i if in is it its me my " +
  "of on or our she so than that the their them then there they this to us was we were what when where which who whom why " +
  "will with would you your about said say says tell told again remember recall yesterday today tomorrow morning " +
  "afternoon evening night week last ago earlier just").split(" "));

// The words of a question worth looking for, for when Claude names none.
export function wordsOf(question) {
  return clip(String(question ?? "").split(/[^\p{L}\p{N}'-]+/u).filter((word) => !STOP.has(word.toLowerCase())));
}

function clip(words) {
  const seen = new Set();
  for (const raw of Array.isArray(words) ? words : []) {
    const word = String(raw ?? "").toLowerCase().replace(/[^\p{L}\p{N}'\- ]+/gu, " ").replace(/\s+/g, " ").trim();
    if (word.length >= 2 && word.length <= 40) seen.add(word);
    if (seen.size >= 12) break;
  }
  return [...seen];
}

// A moment as the phone reads it: ISO 8601 in UTC, without the thousandths.
const stamp = (value) => new Date(value).toISOString().replace(/\.\d{3}Z$/, "Z");
const escaped = (word) => word.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

// One day's write-up as a few lines of text. `label` is the day as the wearer would say it; `whens` collects
// each time written out, against the moment it stands for.
export function digestText(digest, label, { max = 2600, now = Date.now(), whens = new Map() } = {}) {
  const row = (title, items, write) => {
    const made = (Array.isArray(items) ? items : []).map(write).filter(Boolean);
    return made.length ? `${title}: ${made.join("; ")}` : "";
  };
  const extra = (...parts) => {
    const said = parts.filter(Boolean).join("; ");
    return said ? ` (${said})` : "";
  };
  const lines = [
    `== ${label} (${digest.day})${digest.headline ? ": " + digest.headline : ""} ==`,
    digest.brief || "",
    row("Working on", digest.working, (one) => one.what && `${one.what}${one.state ? " — " + one.state : ""}`),
    row("Necessary next", digest.necessary, (one) => one.what && one.what + extra(one.why, one.when)),
    row("The wearer's to do", digest.mine, (one) => one.task && one.task + extra(one.due && "due " + one.due, one.from && "from " + one.from)),
    row("Others said they would", digest.others, (one) => one.task && `${one.who || "someone"}: ${one.task}` + extra(one.due && "due " + one.due)),
    row("Worth finding again", digest.highlights, (one) => one.text && `[${one.kind || "note"}] ${one.text}`),
    row("People", digest.people, (one) => one.name && `${one.name}${one.note ? " — " + one.note : ""}`),
    row("Threads", digest.threads, (one) => one.title && `${one.title}${one.state ? " — " + one.state : ""}`),
    row("Moments", digest.moments, (one) => {
      if (!one.title) return "";
      const at = /^\d\d:\d\d$/.test(one.time || "") ? new Date(`${digest.day}T${one.time}:00`) : null;
      const when = at && !Number.isNaN(at.getTime()) ? shortWhen(at, now) : "";
      if (when) whens.set(when, stamp(at));
      return `${when ? `[${when}] ` : ""}${one.title}${one.gist ? ": " + one.gist : ""}`;
    }),
  ].filter(Boolean).join("\n");
  return lines.length > max ? lines.slice(0, max - 1) + "…" : lines;
}

// The lines of `sessions` that carry any of `words`, best first, each with the two lines before it and the
// one after, written in the order they were said. A session is { title, lines: [{ at, text }] } with `text`
// already carrying who spoke. Returns the text, how many lines matched, and adds to `whens` as digestText does.
export function findLines(sessions, words, { max = 10000, now = Date.now(), whens = new Map(), most = 40 } = {}) {
  const wanted = clip(words).map((word) => ({
    word,
    // A short word must stand alone ("ten" is not in "often"); a longer one may be the start of another.
    test: new RegExp(word.length <= 3 ? `(?<![\\p{L}\\p{N}])${escaped(word)}(?![\\p{L}\\p{N}])` : `(?<![\\p{L}\\p{N}])${escaped(word)}`, "iu"),
  }));
  if (!wanted.length) return { text: "", hits: 0 };
  const found = [];
  sessions.forEach((session, s) => session.lines.forEach((line, l) => {
    const score = wanted.filter(({ test }) => test.test(line.text)).length;
    if (score) found.push({ s, l, score, at: Date.parse(line.at) || 0 });
  }));
  found.sort((a, b) => b.score - a.score || b.at - a.at);
  const show = sessions.map(() => new Set());
  let size = 0;
  let hits = 0;
  for (const hit of found.slice(0, most)) {
    const lines = sessions[hit.s].lines;
    const around = [];
    for (let l = Math.max(0, hit.l - 2); l <= Math.min(lines.length - 1, hit.l + 1); l += 1) if (!show[hit.s].has(l)) around.push(l);
    const cost = around.reduce((sum, l) => sum + lines[l].text.length + 16, 0);
    if (size + cost > max) break;
    for (const l of around) show[hit.s].add(l);
    size += cost;
    hits += 1;
  }
  return { text: written(sessions, show, now, whens), hits };
}

// The last of each session's lines, up to `max` characters in all, for a day nobody has written up yet.
export function lastLines(sessions, { max = 6000, now = Date.now(), whens = new Map() } = {}) {
  const show = sessions.map(() => new Set());
  let size = 0;
  for (let s = sessions.length - 1; s >= 0 && size < max; s -= 1) {
    for (let l = sessions[s].lines.length - 1; l >= 0; l -= 1) {
      const cost = sessions[s].lines[l].text.length + 16;
      if (size + cost > max) break;
      show[s].add(l);
      size += cost;
    }
  }
  return written(sessions, show, now, whens);
}

function written(sessions, show, now, whens) {
  const parts = [];
  sessions.forEach((session, s) => {
    const picked = [...show[s]].sort((a, b) => a - b);
    if (!picked.length) return;
    parts.push(`-- ${session.title} --`);
    picked.forEach((l, index) => {
      if (index && l !== picked[index - 1] + 1) parts.push("…");
      const line = session.lines[l];
      const when = shortWhen(line.at, now);
      whens.set(when, stamp(line.at));
      parts.push(`[${when}] ${line.text}`);
    });
  });
  return parts.join("\n");
}

// The moment an answer says it is from: the last time written in it that the material carried, or "".
export function whenOf(answer, whens) {
  let best = "";
  let at = -1;
  for (const [label, iso] of whens) {
    const found = answer.lastIndexOf(label);
    if (found > at) [best, at] = [iso, found];
  }
  return best;
}
