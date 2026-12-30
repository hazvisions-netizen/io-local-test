// Television, radio, podcasts and songs, told from the wearer's own life: one rule for the relay and for Lens
// without a relay. The relay loads it by relay/media.mjs. Lens carries a copy (ios/OnPhoneHarness/prompts.sh) and
// runs it in JavaScriptCore by ios/Lens/OnPhone/MediaRule.swift. Like rules.mjs it is given values and gives values
// back: no files, no network, no clock, nothing newer than ES2020, and not a word of what was said comes out of it.
//
// Nothing is thrown away on its account. A line it takes for media is marked, and what is marked makes no card,
// task or memory. A lecture, a sermon and a call are real life with one long speaker, and by length, loudness and
// voice alone they are the same as a podcast. So those signals never decide it: something only a broadcast has must
// be there as well (`plain`): music under the speech, words only a presenter says, or a voice that was heard in such
// a stretch before. When in doubt a line is taken for real.
globalThis.GlassesMedia = (() => {
"use strict";

const MINUTE = 60000;
const MEDIA = {
  window: 10 * MINUTE,  // what is weighed: the lines of the last ten minutes,
  gap: 3 * MINUTE,      // back to the last time nobody spoke for this long
  hour: 60 * MINUTE,    // how far back a voice is known from a marked line, and a correction holds
  enter: 4,             // points for a stretch to be taken for media
  stay: 3,              // and to go on being taken for it
  least: 20,            // seconds of other people's speech below which nothing is said
  tail: 2 * MINUTE,     // how long after the last plain sign lines are still marked
  near: 8000,           // this close to the wearer's own words, a line is an answer or a question to them
  under: 0.3,           // of a line with music under it, for the line to be a plain sign
  song: 0.5,            // of a line that is music with no speech, for the words to be a song's
};

// Words said to an audience that is not in the room. Each is one kind; two kinds are worth more than one twice. What a
// teacher or a speaker says too ("after the break", "thanks for listening", "our sponsors") is left out on purpose.
const CUES = [
  /\b(?:stay tuned|don'?t touch that dial|(?:we'?ll|we will) be right back after|after (?:the|this|these|a) (?:short |quick )?(?:commercials?|ad|messages?)(?: break)?)\b/i,
  /\b(?:this (?:episode|podcast|show|video|program(?:me)?|portion of the show) is (?:brought to you|sponsored|made possible)|today'?s sponsor|(?:use|enter) (?:the )?(?:promo |offer |discount )?code \w+ (?:at checkout|for \d+)|terms and conditions apply|side effects may include|ask your doctor (?:if|about) \w+ is right)\b/i,
  /\b(?:like and subscribe|(?:hit|smash) (?:the |that )?(?:subscribe|like|bell)|subscribe to (?:the|our|this|my) (?:channel|podcast)|wherever you get your podcasts|(?:leave|give) us a (?:five.star )?(?:review|rating) on|link in the description)\b/i,
  /\b(?:welcome (?:back )?to (?:another episode of|this week'?s episode)|welcome (?:back )?to (?:the|my|our) (?:show|podcast|channel)|(?:in|on) (?:this|today'?s|last week'?s|next week'?s) episode|previously on|you'?re (?:listening to|watching) \w+)\b/i,
  /\b(?:(?:our|tonight'?s|today'?s) top stor(?:y|ies)|back to you in the studio|(?:reporting|live) (?:for|from) [\w' ]{1,30}(?:news|studio|newsroom)|(?:here (?:is|are)|and now) the (?:headlines|weather forecast)|traffic and weather)\b/i,
  /\b(?:you'?re on(?: the)? air|(?:\d{2,3}\.\d) ?fm\b|number one hits|(?:that|this) was [\w' ]{2,40} (?:with|by) [\w' ]{2,40} on [\w' .]{1,20}radio)/i,
];
// What Whisper writes where it hears music or an audience.
const NOTED = /[♪♫🎵🎶]|[[(*](?:[\w ]{0,24}\b)?(?:music|singing|theme song|applause|laughter|jingle)(?:\b[\w ]{0,24})?[\])*]/iu;

// The kinds of cue in a line, as numbers: what is kept of it for the rule where the words themselves are not.
const cues = (text) => CUES.map((pattern, index) => (pattern.test(String(text || "")) ? index + 1 : 0)).filter(Boolean);
// Whether the recogniser itself wrote down music there, and whether that is all it wrote.
const noted = (text) => NOTED.test(String(text || ""));
const sung = (text) => /^\s*[♪♫🎵🎶].*[♪♫🎵🎶]\s*$/su.test(String(text || ""));

// What each sign is worth. Only those above nothing are ever changed by a correction.
const WORTH = {
  cue: 1, cues: 3, music: 3, "some music": 1, voice: 3, long: 1, "very long": 2, "many voices": 1, steady: 0.5,
  "own voice": -4, "some own voice": -2, named: -1, "real voice": -4,
};
const POSITIVE = Object.keys(WORTH).filter((name) => WORTH[name] > 0);

const sum = (list, of) => list.reduce((total, one) => total + of(one), 0);
const secondsOf = (line) => (line.s > 0 ? line.s : 2);

// `lines` are what was heard, oldest first, the last one the newest, at least an hour of them where there is that much:
//   at      when, in milliseconds              s       how long, in seconds
//   who     "wearer", "named" (a person the wearer has named), "other", or "" when it cannot be told
//   voice   the id of a voice, where there are voiceprints
//   db      how loud                           cues    what `cues` found
//   under   how much of it had music under the speech, 0 to 1     song  how much was music alone
//   marked  it is marked as media              set     "real" or "media", when the wearer said which
// `learnt` is what corrections have taught (`learn`). Returned:
//   verdict "media" or "real" for the stretch that is going on
//   line     whether the newest line is media: then nothing is to come of it
//   score, signals   the points and what they are for
//   mark    the places in `lines` to be marked now        clear   and those not to be any more
function judge(lines, learnt = {}) {
  const none = { verdict: "real", line: false, score: 0, signals: {}, mark: [], clear: [] };
  const list = Array.isArray(lines) ? lines : [];
  if (!list.length) return none;
  const newest = list[list.length - 1];
  let first = list.length - 1;
  while (first > 0 && list[first].at - (list[first - 1].at + secondsOf(list[first - 1]) * 1000) <= MEDIA.gap && newest.at - list[first - 1].at <= MEDIA.hour) first -= 1;
  const stretch = list.map((line, index) => ({ ...line, index, secs: secondsOf(line), cues: line.cues || [] })).slice(first);
  const recent = stretch.filter((line) => newest.at - line.at <= MEDIA.window);
  const mine = (line) => line.who === "wearer";
  const exempt = (line) => mine(line) || line.who === "named";
  const song = (line) => line.song >= MEDIA.song && !exempt(line);
  const others = recent.filter((line) => !exempt(line) && !song(line));
  const talk = sum(others, (line) => line.secs);
  const wearer = sum(recent.filter(mine), (line) => line.secs);
  const named = sum(recent.filter((line) => line.who === "named"), (line) => line.secs);
  const part = (some, all) => (all > 0 ? some / all : 0);

  // A voice that said a presenter's words in a line marked in the last hour, or that the wearer said was one. Music does not
  // make a voice a presenter's: there is music where friends meet as well.
  const voices = learnt.voices || {};
  const presenters = new Set(stretch.filter((line) => line.voice && !exempt(line) && line.set !== "real" && (line.set === "media" || (line.marked && line.cues.length > 0))).map((line) => line.voice));
  const presenter = (line) => Boolean(line.voice) && voices[line.voice] !== "real" && (voices[line.voice] === "media" || presenters.has(line.voice));
  const plain = (line) => line.cues.length > 0 || line.under >= MEDIA.under || presenter(line);

  const points = {};
  const put = (name) => {
    const change = learnt.worth && learnt.worth[name];
    points[name] = Math.round(WORTH[name] * (WORTH[name] > 0 && change > 0 ? change : 1) * 100) / 100;
  };
  if (talk >= MEDIA.least) {
    const kinds = new Set(others.reduce((all, line) => all.concat(line.cues), []));
    if (kinds.size) put(kinds.size > 1 ? "cues" : "cue");
    const looked = others.filter((line) => typeof line.under === "number");
    const under = part(sum(looked, (line) => line.under * line.secs), sum(looked, (line) => line.secs));
    if (sum(looked, (line) => line.secs) >= MEDIA.least && under >= 0.15) put(under >= 0.4 ? "music" : "some music");
    if (part(sum(others.filter(presenter), (line) => line.secs), talk) >= 0.3) put("voice");
    if (part(sum(others.filter((line) => line.voice && voices[line.voice] === "real"), (line) => line.secs), talk) >= 0.3) put("real voice");
    // That the wearer said nothing is only known where it can be told whether they did.
    if (part(sum(others.filter((line) => line.who === "other"), (line) => line.secs), talk) >= 0.5 && talk >= 90) put(talk >= 300 ? "very long" : "long");
    const loud = others.map((line) => line.db).filter((db) => typeof db === "number" && Number.isFinite(db));
    const middle = part(sum(loud, (db) => db), loud.length);
    if (loud.length >= 12 && Math.sqrt(part(sum(loud, (db) => (db - middle) ** 2), loud.length)) < 2.5) put("steady");
    const own = part(wearer, wearer + talk);
    if (own >= 0.05) put(own >= 0.2 ? "own voice" : "some own voice");
    // Four people at a table with music on are no film while the wearer talks with them.
    else if (talk >= 90 && new Set(others.map((line) => line.voice).filter(Boolean)).size >= 4) put("many voices");
    if (part(named, named + talk) >= 0.1) put("named");
  }
  const score = Math.round(sum(Object.keys(points), (name) => points[name]) * 100) / 100;
  // Easier to stay in than to enter, except while the wearer is talking too.
  const going = !points["some own voice"] && recent.some((line) => line.marked && !line.set && !song(line));
  const said = stretch.filter((line) => line.set);
  let media = score >= (going ? MEDIA.stay : MEDIA.enter) && others.some(plain);
  // What the wearer said of this stretch holds until it ends, or until they are plainly talking with somebody.
  const held = said.length ? said[said.length - 1].set : "";
  if (held) media = held === "media" && !points["own voice"];

  const close = (line) => recent.some((one) => mine(one) && Math.abs(line.at < one.at ? one.at - (line.at + line.secs * 1000) : line.at - (one.at + one.secs * 1000)) <= MEDIA.near);
  const signs = others.filter((line) => plain(line) || (held === "media" && line.set === "media"));
  const from = signs.length ? signs[0].at : Infinity;
  const until = held === "media" ? Infinity : signs.length ? signs[signs.length - 1].at + MEDIA.tail : -Infinity;
  const mark = [];
  const clear = [];
  const free = (line) => exempt(line) || (close(line) && !song(line));
  for (const line of recent) {
    if (line.set) continue;
    const wanted = !free(line) && ((song(line) && held !== "real") || (media && line.at >= from && line.at <= until));
    if (wanted && !line.marked) mark.push(line.index);
    // Taken back only for what was said to the wearer: a stretch that ends does not make what came before it real.
    if (line.marked && free(line)) clear.push(line.index);
  }
  // In the quiet parts of a film nothing is marked yet, and still nothing is to come of them.
  const last = stretch[stretch.length - 1];
  const line = last.set ? last.set === "media" : !free(last) && (media || (song(last) && held !== "real"));
  return { verdict: media ? "media" : "real", line, score, signals: points, mark, clear };
}

// What a correction teaches: `lines` as `judge` takes them, ending with the last line corrected, `chosen` the places in
// it of those corrected, `set` what the wearer said they are. The signs that spoke for the wrong answer count for less
// from now on, within bounds, and those that were right against it for a little more. A voice, where there are
// voiceprints, is remembered by its id as a presenter's or as a real person's. Only on the machine that was told.
const TAUGHT = { less: 0.8, least: 0.4, more: 1.15, most: 1.5, voices: 200 };
function learn(learnt, lines, chosen, set) {
  const worth = { ...((learnt && learnt.worth) || {}) };
  const voices = { ...((learnt && learnt.voices) || {}) };
  const list = Array.isArray(lines) ? lines : [];
  const lookedAt = (Array.isArray(chosen) ? chosen : []).map((index) => list[index]).filter(Boolean);
  const wrong = lookedAt.some((line) => Boolean(line.marked) !== (set === "media"));
  if (wrong && (set === "real" || set === "media")) {
    const { signals } = judge(list.map((line) => ({ ...line, set: undefined })), learnt || {});
    for (const name of POSITIVE) {
      if (!signals[name]) continue;
      const now = worth[name] || 1;
      worth[name] = Math.round((set === "real" ? Math.max(TAUGHT.least, now * TAUGHT.less) : Math.min(TAUGHT.most, now * TAUGHT.more)) * 1000) / 1000;
    }
    for (const line of lookedAt) {
      if (!line.voice || line.who === "wearer" || line.who === "named") continue;
      delete voices[line.voice];
      voices[line.voice] = set;
    }
  }
  const kept = Object.keys(voices).slice(-TAUGHT.voices);
  return { worth, voices: kept.reduce((all, id) => ({ ...all, [id]: voices[id] }), {}) };
}

// A question about something watched or listened to: then what is marked is looked through as well.
const asksMedia = (question) =>
  /\b(?:tv|telly|television|radio|podcasts?|movies?|films?|documentar(?:y|ies)|episodes?|sitcom|series|broadcast|songs?|lyrics|audiobooks?|youtube|netflix|commercials?|adverts?|on the news|the news (?:say|said)|(?:watch|listen)(?:ed|ing)? (?:to )?(?:on|the|a|last|yesterday|today|tonight))\b/i.test(String(question || ""));

// For the log: the verdict, the points and what for. Never words and never a name.
const said = (made, lines) => {
  const signs = Object.keys(made.signals).map((name) => `${name.replace(/ /g, "-")}:${made.signals[name]}`).join(",") || "none";
  return `media: ${made.verdict} score=${made.score} signs=${signs} marked=${made.mark.length} cleared=${made.clear.length} of=${lines}`;
};

const rules = { MEDIA, WORTH, cues, noted, sung, judge, learn, asksMedia, said };

// For Swift, as `call` in rules.mjs.
function call(name, args) {
  if (!Object.keys(rules).includes(name)) throw new Error(`There is no rule "${name}".`);
  return JSON.stringify({ value: typeof rules[name] === "function" ? rules[name](...JSON.parse(args)) : rules[name] });
}

return { ...rules, call };
})();
