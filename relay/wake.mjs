// "Hey Claude, ..." said out loud during all-day listening: finds the question in what was heard.
//
// Speech recognition writes the name several ways, so the near-misses count too. A question cut in
// two by the end of a piece of audio is finished from the start of the next piece.
//
// The wearer can choose another phrase (`checkPhrase`). "Hey Claude" keeps the list of mishearings written
// for it by hand; any other phrase is matched by how its words sound and are spelt (`finder`).

export const DEFAULT_PHRASE = "Hey Claude";

const CALL = /\b(?:hey|hay|hi|ok|okay)[\s,.!]+(?:claude|claud|clawd|clawed|cloud|clod|klaud|klod)\b[\s,.!?:;-]*/gi;
const WAIT_MS = 45000;
const MAX = 400;

const words = (text) => text.split(/\s+/).filter(Boolean).length;
const tidy = (text) => text.replace(/\s+/g, " ").trim().slice(0, MAX);

// --- a phrase of the wearer's own -------------------------------------------------------------------------

const PHRASE_MAX = 32;
// One is as good as another in front of a name, as with "Hey Claude".
const GREETINGS = new Set(["hey", "hay", "hi", "ok", "okay"]);
// Words said all day long. A phrase of nothing else would go off by itself, and none of them, heard in place
// of a word of the phrase, is taken for a mishearing of it.
const COMMON = new Set((
  "a about after again ago all alas almost alone also always am an and another any anyone anything are around as ask at away " +
  "baby back bad be because bed been before best better between big body boy bring but buy by bye call came can car care come " +
  "cool could cut day dad did do does dog done door down each eat else end enough even ever every everyone everything eye " +
  "face family far fast feel few find fine first five folks food for four friend friends from fun funny game gave get girl give go god " +
  "going gone good got great guess guy guys had half hand happy hard has hate have he head hear heard hello help her here hers hey " +
  "hay hi him his hold home honey hope hot house how i idea if in into is it its job just keep kid kids kind knew know last late " +
  "later leave left less let lets life like listed little live long look lot love made make man many may maybe me mean men might " +
  "mind mine miss mix mom money more morning most mother move much music must my name need never new next nice night no nobody " +
  "none not nothing now number of off oh ok okay old on once one only open or other our out over own part people phone place " +
  "play please pretty put question quick quite ran read ready real really right room run said same saw say school see seen she " +
  "should show side sit so some somebody someone something soon sorry sound start stay still stop store stuff such sure take " +
  "talk tell than thank thanks that the their them then there these they thing things think this those though three through time " +
  "to today together told tomorrow tonight too took town try turn two under until up us use very wait walk want was watch water " +
  "way we week well went were what when where which while who whole why will wish with woman women word work world would wow " +
  "wrong yeah year yes yet you young your yours"
).split(" "));

const plain = (word) => word.normalize("NFD").replace(/\p{M}+/gu, "").toLowerCase();
const spelt = (word) => word.replace(/(.)\1+/g, "$1");

// About how many syllables: runs of vowels, less a silent e at the end, more where two vowels are said apart.
export function syllables(word) {
  const w = plain(word);
  if (w === "ok") return 2;
  const runs = (w.match(/[aeiouy]+/g) || []).length;
  const silent = runs > 1 && /[^aeiouy]e$/.test(w) && !/[^aeiouyl]le$/.test(w) ? 1 : 0;
  const apart = (w.match(/(?<=[^tscg])i[aou]|(?<=[^gp])eo|(?<=[^qg])ua|(?<=[^aeiou])y[aeo]/g) || []).length;
  return Math.max(1, runs - silent + apart);
}

// The phrase to use, tidied, or why it cannot be: { phrase } or { reason }.
export function checkPhrase(given) {
  const phrase = String(given ?? "").normalize("NFC").replace(/\s+/g, " ").trim();
  // The one it comes with is short of a syllable, and has its own list of mishearings to make up for it.
  if (phrase.toLowerCase() === DEFAULT_PHRASE.toLowerCase()) return { phrase: DEFAULT_PHRASE };
  if (!phrase) return { reason: "Type a phrase of 2 to 4 words." };
  if (phrase.length > PHRASE_MAX) return { reason: `That is too long. Use at most ${PHRASE_MAX} characters.` };
  const said = phrase.split(" ").map(plain);
  if (!said.every((word) => /^[a-z]+$/.test(word))) return { reason: "Use letters only, no figures or punctuation." };
  if (said.length < 2 || said.length > 4) return { reason: "Use 2 to 4 words." };
  if (said.every((word) => COMMON.has(word))) return { reason: "Those words are said too often. Add a name or a less common word." };
  if (said.reduce((sum, word) => sum + syllables(word), 0) < 3) return { reason: "That is too short to hear reliably. Use at least 3 syllables." };
  return { phrase };
}

// How a word sounds, roughly: its consonants, with those easily taken for each other made the same, and a mark
// for a vowel at either end ("Carla" is not "Carl", "Atlas" is not "tles").
export function soundOf(word) {
  let w = spelt(plain(word))
    .replace(/^(?:kn|gn|pn)/, "n").replace(/^wr/, "r").replace(/^x/, "s").replace(/^wh/, "w").replace(/mb$/, "m")
    .replace(/tch|ch/g, "j").replace(/sch|sh/g, "s").replace(/ph/g, "f").replace(/th/g, "t").replace(/gh(?=[^aeiouy]|$)/g, "")
    .replace(/dg(?=[eiy])/g, "j").replace(/ck/g, "k").replace(/st(?=en$|le$)/g, "s")
    .replace(/c(?=[eiy])/g, "s").replace(/g(?=[eiy])/g, "j").replace(/qu?/g, "k").replace(/x/g, "ks");
  if (w.length > 3) w = w.replace(/(?<=[^aeiouy])e$/, "");
  const open = /[aeiouy]$/.test(w) ? "*" : "";
  const start = /^[aeiou]/.test(w) ? "*" : "";
  const bones = w.replace(/(?<=.)[hw]/g, "").replace(/(?<=.)y|[aeiou]/g, "")
    .replace(/[cg]/g, "k").replace(/z/g, "s").replace(/v/g, "f").replace(/b/g, "p").replace(/d/g, "t");
  return start + spelt(bones) + open;
}

export function apart(a, b) {
  let row = Array.from({ length: b.length + 1 }, (_, i) => i);
  for (let i = 1; i <= a.length; i += 1) {
    const next = [i];
    for (let j = 1; j <= b.length; j += 1) next[j] = Math.min(next[j - 1] + 1, row[j] + 1, row[j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1));
    row = next;
  }
  return row[b.length];
}

// The name it comes with, in a phrase of the wearer's own ("Okay Claude").
const CLAUDE = new Set(["claude", "claud", "clawd", "clawed", "cloud", "clod", "klaud", "klod"]);

// How far what was heard is from a word of the phrase, in letters, or null when it is another word.
function off(heard, word, greeted) {
  if (heard === word) return 0;
  if (word === "claude" && CLAUDE.has(heard)) return 0;
  if (word.length < 4 || COMMON.has(word) || COMMON.has(heard)) return null;
  const [a, b] = [spelt(heard), spelt(word)];
  const letters = apart(a, b);
  const [x, y] = [soundOf(heard), soundOf(word)];
  // Said the same and written otherwise. With no "hey" in front to set it apart from talk, one letter at most.
  if (x === y) return letters <= (greeted ? Math.max(1, Math.floor(b.length / 3)) : 1) ? letters : null;
  // A consonant misheard inside a longer word. Not at either end, where it makes another word: "listens".
  const near = b.length >= 9 ? 2 : b.length >= 6 ? 1 : 0;
  return letters <= near && x[0] === y[0] && a.at(-1) === b.at(-1) && apart(x, y) <= 1 ? letters : null;
}

// Where the phrase is said: a function of the text giving [start, end] of the last time, or null.
function finder(phrase) {
  const target = phrase.split(" ").map(plain);
  const greeted = GREETINGS.has(target[0]);
  const whole = spelt(target.join(""));
  const rest = spelt(target.slice(1).join(""));

  const same = (heard) => {
    if (heard.length === target.length) {
      let sum = 0;
      for (const [i, word] of target.entries()) {
        const by = i === 0 && greeted ? (GREETINGS.has(heard[0]) ? 0 : null) : off(heard[i], word, greeted);
        if (by === null) return false;
        sum += by;
      }
      return sum <= Math.max(2, Math.floor(phrase.length / 5));
    }
    // Written as one word more or fewer ("jar vis", "heyjarvis"): then the letters have to be the same.
    if (greeted && heard.length > 1 && GREETINGS.has(heard[0])) return spelt(heard.slice(1).join("")) === rest;
    return spelt(heard.join("")) === whole;
  };

  return (text) => {
    const said = [...text.matchAll(/[\p{L}\p{M}\p{N}]+/gu)].map((m) => ({ word: plain(m[0]), from: m.index, to: m.index + m[0].length }));
    for (let i = said.length - 1; i >= 0; i -= 1) {
      for (const size of [target.length, target.length + 1, target.length - 1]) {
        const run = said.slice(i, i + size);
        if (!size || run.length < size) continue;
        if (!run.every((one, k) => !k || /^[\s,.!-]+$/.test(text.slice(run[k - 1].to, one.from)))) continue;
        if (same(run.map((one) => one.word))) return [run[0].from, run.at(-1).to];
      }
    }
    return null;
  };
}

let made = { phrase: "", find: null };

// The words after the last call in `heard`, or null when there is none.
function after(heard, phrase) {
  if (phrase === DEFAULT_PHRASE) {
    let last = null;
    for (const match of heard.matchAll(CALL)) last = match;
    return last && heard.slice(last.index + last[0].length);
  }
  if (made.phrase !== phrase) made = { phrase, find: finder(phrase) };
  const at = made.find(heard);
  return at && heard.slice(at[1]).replace(/^[\s,.!?:;-]+/, "");
}

// Nothing but the phrase, said once: the wearer calling and stopping for breath.
export const onlyCalled = (text, phrase) => {
  const bare = (words) => plain(words).replace(/[^\p{L}\p{N}]+/gu, " ").trim();
  return bare(text) === bare(phrase);
};

// `text` is one piece as transcribed; `waiting` is what the piece before left unfinished, or null.
// `phrase` is what calls it, as `checkPhrase` gave it.
// Returns the question to answer ("" if none) and what is left waiting for the next piece.
export function wake(text, waiting = null, now = Date.now(), phrase = DEFAULT_PHRASE) {
  const heard = tidy(String(text || ""));
  const said = after(heard, phrase);
  if (said !== null) {
    const rest = tidy(said);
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
