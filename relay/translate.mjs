// Small things live translation turns on, kept apart from the relay so they can be tested by themselves.

// Whether a recording is already what everything here works on: a WAV file of 16 kHz, one channel, 16-bit
// samples, with nothing between its header and its sound.
export function plainWav(audio) {
  return audio.length > 44
    && audio.toString("latin1", 0, 4) === "RIFF" && audio.toString("latin1", 8, 16) === "WAVEfmt "
    && audio.readUInt32LE(16) === 16 && audio.readUInt16LE(20) === 1 && audio.readUInt16LE(22) === 1
    && audio.readUInt32LE(24) === 16000 && audio.readUInt16LE(34) === 16
    && audio.toString("latin1", 36, 40) === "data";
}

// The likeliest language, by its two letters, from what Whisper gives as { de: 0.9, en: 0.01, ... }: of those
// in `among`, or of all of them. "" when it gave no such thing.
export function likeliest(probabilities, among = null) {
  let best = "";
  for (const [language, chance] of Object.entries(probabilities && typeof probabilities === "object" ? probabilities : {})) {
    if (among && !among.includes(language)) continue;
    if (typeof chance === "number" && (!best || chance > probabilities[best])) best = language;
  }
  return best;
}

const plain = (text) => String(text || "").toLowerCase().replace(/[^\p{L}\p{N}]+/gu, " ").trim().split(" ").filter(Boolean);

// Whether what Whisper wrote is mostly the lines it was handed beforehand: four words or more, and most of
// its runs of three words found there. Something really said again comes back the same without those lines.
export function echoes(text, earlier) {
  const words = plain(text);
  if (words.length < 4) return false;
  const before = " " + plain(earlier).join(" ") + " ";
  let found = 0;
  for (let i = 0; i + 3 <= words.length; i += 1) if (before.includes(" " + words.slice(i, i + 3).join(" ") + " ")) found += 1;
  return found >= 0.6 * (words.length - 2);
}

// --- how to say it --------------------------------------------------------------------------------------------
// In a conversation both ways, what the wearer says in English comes back in the other language with how to say
// it: a respelling an American reads aloud at a glance. The glasses' font draws Latin letters (ä, ß and ñ among
// them) and no Devanagari, so German and Spanish are shown with the respelling under them, and Hindi and Marathi
// as the respelling with what it means under it.

// The languages a conversation can be held in besides English, and what each is written in.
export const SAID = {
  de: { name: "German", script: "the Latin alphabet with ä, ö, ü and ß", drawn: true },
  es: { name: "Spanish", script: "the Latin alphabet with its accents, ñ, ¿ and ¡", drawn: true },
  hi: { name: "Hindi", script: "Devanagari", drawn: false },
  mr: { name: "Marathi", script: "Devanagari", drawn: false },
};

// "hi-en" is a conversation in Hindi and English: "hi". "" for anything else.
export const pairOf = (from) => /^(de|es|hi|mr)-en$/.exec(String(from ?? ""))?.[1] || "";

// One fixed way of respelling each language, so the same sound is always written the same.
const INDIC =
  "long vowels doubled: aa, ee, oo; short a as 'a', short i as 'i', short u as 'u'; e as 'e', o as 'o', ai as " +
  "'ai', au as 'au'; aspirated consonants with an h: kh, gh, chh, jh, th, dh, ph, bh; retroflex and dental " +
  "consonants written the same plain way: t, d, n; ch for the unaspirated palatal; sh for both sh sounds; a " +
  "nasal vowel as the vowel and n; a final or dropped inherent 'a' is not written when it is not said. Put in " +
  "capitals the syllable that carries the weight (a long vowel or a closed syllable). ";
const SCHEMES = {
  de:
    "ch as 'kh'; sch as 'sh'; w as 'v'; v as 'f'; z as 'ts'; j as 'y'; s before a vowel as 'z'; ß as 'ss'; " +
    "ei as 'ai'; ie as 'ee'; eu and äu as 'oy'; au as 'ow'; ä as 'eh'; ö as 'oe'; ü as 'ue'; long u as 'oo'; " +
    "long a as 'ah'; a final e as 'eh'. Example: \"Guten Morgen, ich möchte zwei Brötchen\" is " +
    "\"GOO-ten MOR-gen, ikh MOEKH-teh tsvai BROET-khen\".",
  es:
    "Latin American pronunciation. The rolled rr, and r at the start of a word, as 'rr'; j, and g before e or i, " +
    "as 'h'; ll and y as 'y'; ñ as 'ny'; h is silent; z, and c before e or i, as 's'; qu as 'k'; v as 'b'; a as " +
    "'ah', e as 'eh', i as 'ee', o as 'oh', u as 'oo'. Example: \"¿Dónde está el baño?\" is " +
    "\"DOHN-deh ehs-TAH el BAH-nyoh?\".",
  hi: INDIC + "The letter for gy as 'gy'. Example: \"आप कैसे हैं?\" is \"aap KAI-se hain?\".",
  mr:
    INDIC + "The Marathi l (ळ) as 'l'; the letter for dnya as 'dny'. Example: \"तुम्ही कसे आहात?\" is " +
    "\"TUM-hee KA-se AA-haat?\".",
};
// Marathi and Hindi share a script and many words, and asked for one a model slips into the other.
const APART = {
  hi: "The rendering is Hindi, never Marathi: 'है', 'नहीं', 'क्या', 'और', never 'आहे', 'नाही', 'काय', 'आणि'. ",
  mr:
    "The rendering is Marathi, never Hindi: Marathi words and grammar throughout ('आहे', 'नाही', 'काय', 'आणि', " +
    "'मला', 'तुम्ही'), never the Hindi 'है', 'नहीं', 'क्या', 'और', 'मुझे', 'आप'. ",
};

// What Claude is told for a finished sentence in a conversation between `language` and English.
export function sayRules(language) {
  const { name, script } = SAID[language];
  return (
    `You are a live interpreter for someone wearing smart glasses, in a conversation between ${name} speakers and ` +
    "English speakers, transcribed by a speech recogniser that makes mistakes. The wearer speaks English and reads " +
    `your answer aloud. Reply with one JSON object and nothing else, of the form {"spoken": "...", "translation": ` +
    `"...", "phrases": [{"text": "...", "say": "...", "means": "..."}]}. "spoken" is "${language}" when the new ` +
    `line is ${name}, "en" when it is English, and "none" when it is noise or meaningless. When the new line is ` +
    `${name}: "translation" is a natural English rendering of it and "phrases" is []. When the new line is ` +
    `English: "translation" is a natural ${name} rendering of it, in the informal register a family uses, written ` +
    `in ${script}; and "phrases" is that same rendering cut, in order and with nothing left out, into phrases of ` +
    `at most six words, each with "text" (the phrase as written in "translation"), "say" (how to say it) and ` +
    `"means" (what that phrase means, in English). ` + respelt(name, language)
  );
}

// How "say" is to be written, for a language by its name and, where it has them, its own rules.
function respelt(name, language) {
  return (
    (APART[language] || "") +
    `"say" is a respelling an American English speaker can read aloud at a glance: plain ASCII letters only, no ` +
    "IPA, no accents or other marks; one respelled word for each word of the phrase, in the same order; the " +
    "syllables of a word joined by hyphens; the stressed syllable of each word of more than one syllable in " +
    "CAPITALS and everything else in lower case; commas and question marks kept. Always spell the same sound " +
    `the same way: ${SCHEMES[language] || ANYWHERE} A name is respelled as it is said in ${name}. A number is written out in ` +
    `${name} words in "text" and respelled like any other word, never left as digits. `
  );
}

// For a language with no rules of its own.
const ANYWHERE =
  "the plainest English spelling of each sound: vowels as 'ah', 'eh', 'ee', 'oh', 'oo', and 'uh' for a weak " +
  "one; 'kh' for the sound at the end of 'Bach'; 'zh' for the s of 'measure'; 'ny' and 'ly' for the soft n and " +
  "l; 'rr' for a rolled r; a language written without spaces is respelled a word at a time; tones are not marked.";

// --- any language, both ways ----------------------------------------------------------------------------------
// Left to itself the relay works out the pair: the other person's language is learnt from what they say, and
// what the wearer then says in English comes back in it. The wearer can also name it aloud.

// What Whisper and Claude call each language, by its English name. English is not one: it is always the other half.
export const TONGUES = {
  afrikaans: "af", albanian: "sq", amharic: "am", arabic: "ar", armenian: "hy", bengali: "bn", bulgarian: "bg",
  burmese: "my", cantonese: "yue", catalan: "ca", chinese: "zh", croatian: "hr", czech: "cs", danish: "da",
  dutch: "nl", estonian: "et", farsi: "fa", filipino: "tl", finnish: "fi", french: "fr", georgian: "ka",
  german: "de", greek: "el", gujarati: "gu", hebrew: "he", hindi: "hi", hungarian: "hu", icelandic: "is",
  indonesian: "id", italian: "it", japanese: "ja", kannada: "kn", khmer: "km", korean: "ko", lao: "lo",
  latvian: "lv", lithuanian: "lt", malay: "ms", malayalam: "ml", mandarin: "zh", marathi: "mr", nepali: "ne",
  norwegian: "no", persian: "fa", polish: "pl", portuguese: "pt", punjabi: "pa", romanian: "ro", russian: "ru",
  serbian: "sr", slovak: "sk", slovenian: "sl", spanish: "es", swahili: "sw", swedish: "sv", tagalog: "tl",
  tamil: "ta", telugu: "te", thai: "th", turkish: "tr", ukrainian: "uk", urdu: "ur", vietnamese: "vi", welsh: "cy",
};
const NAMES = Object.keys(TONGUES).sort((a, b) => b.length - a.length).join("|");
const title = (name) => name.charAt(0).toUpperCase() + name.slice(1).toLowerCase();
const tongue = (name) => ({ code: TONGUES[name.toLowerCase()], name: title(name) });

// The wearer naming the language aloud: "in German", "to Spanish", "Marathi", "translate into Polish", and in
// one go "say it in German: where is the station". Gives { tongue: { code, name }, rest } with `rest` the
// sentence to render, "" when there is none; null when the line is anything else.
export function toldTongue(heard) {
  const line = String(heard ?? "").replace(/\s+/g, " ").trim();
  const alone = new RegExp(
    `^(?:(?:please|okay|ok)[, ]+)?(?:(?:translate|say|speak|switch|change)(?: (?:it|this|that))? )?(?:(?:in|to|into) )?(${NAMES})(?:,? please)?[.!?]*$`, "i",
  ).exec(line);
  if (alone) return { tongue: tongue(alone[1]), rest: "" };
  const withIt =
    new RegExp(`^(?:please )?(?:say|translate)(?: (?:it|this|that))? (?:in|to|into) (${NAMES})\\s*[:,;.-]?\\s+(\\S.*)$`, "i").exec(line) ||
    new RegExp(`^(?:in|to|into) (${NAMES})\\s*[:,;-]\\s*(\\S.*)$`, "i").exec(line);
  return withIt ? { tongue: tongue(withIt[1]), rest: withIt[2].trim() } : null;
}

// Which language a line was in, from what Claude made of its words and script (`code`, `name`): preferred to
// Whisper's label, which is a guess from the sound. Marathi called Hindi, or Hindi called Marathi, is put right
// by the words only one of them has.
export function seenTongue(code, name, heard) {
  let seen = String(code ?? "").toLowerCase();
  if (!/^[a-z]{2,3}$/.test(seen) || seen === "en") return null;
  let called = String(name ?? "").trim();
  if ((seen === "hi" || seen === "mr") && wrongTongue(heard, seen)) {
    seen = seen === "hi" ? "mr" : "hi";
    called = "";
  }
  const listed = Object.keys(TONGUES).find((one) => TONGUES[one] === seen);
  return { code: seen, name: /^[A-Za-z][A-Za-z ()-]{1,30}$/.test(called) ? title(called) : listed ? title(listed) : seen.toUpperCase() };
}

// Enough of a sentence to trust what language it was in: a second and a half, and more than a word or two.
export const enoughSaid = (heard, seconds) => seconds >= 1.5 && (String(heard ?? "").match(/\p{L}/gu) || []).length >= 8;

export const TONGUE_KEPT = 600000;   // ten quiet minutes, and the conversation's language is forgotten
export const HINT = "Waiting to hear their language";

// The conversation's other language, kept in `state` as { tongue, rival, at }. `seen` is the language of a
// sentence somebody said (a `seenTongue`), `enough` whether there was enough of it to go by. The first one
// heard is taken; after that another is taken only when it is heard twice running, so one sentence misheard
// does not change it. Returns whether the language changed.
export function learnTongue(state, seen, enough, now = Date.now()) {
  if (now - (state.at || 0) > TONGUE_KEPT) {
    state.tongue = null;
    state.rival = null;
  }
  state.at = now;
  if (!seen || !enough) return false;
  if (!state.tongue) {
    state.tongue = seen;
    state.rival = null;
    return true;
  }
  if (state.tongue.code === seen.code) {
    state.rival = null;
    return false;
  }
  if (state.rival?.code !== seen.code) {
    state.rival = { code: seen.code, times: 1 };
    return false;
  }
  state.tongue = seen;
  state.rival = null;
  return true;
}

// What Claude is told for a finished sentence when the pair is worked out as it goes. `other` is the
// conversation's other language as { code, name }, or null while it is not known.
export function autoRules(other) {
  return (
    "You are a live interpreter for someone wearing smart glasses, in a conversation transcribed by a speech " +
    "recogniser that makes mistakes. The wearer speaks English and reads your answer; the people they talk to " +
    `may speak any language. Reply with one JSON object and nothing else, of the form {"spoken": "...", ` +
    `"language": "...", "translation": "...", "phrases": [{"text": "...", "say": "...", "means": "..."}]}. ` +
    `"spoken" is the two-letter ISO 639-1 code of the language the new line is in, "en" for English, judged from ` +
    `the words and script of the new line itself and not from the earlier lines, and "none" when it is noise or ` +
    `meaningless. "language" is the English name of that language. Hindi, Marathi and Urdu are told apart by ` +
    `their words. When the new line is not English: "translation" is a natural English rendering of it and ` +
    `"phrases" is []. ` +
    (other
      ? `When the new line is English, the wearer is speaking to someone who speaks ${other.name}: "translation" ` +
        `is a natural ${other.name} rendering of it, in the informal register a family uses, written in the script ` +
        `${other.name} is ordinarily written in; and "phrases" is that same rendering cut, in order and with ` +
        `nothing left out, into phrases of at most six words, each with "text" (the phrase as written in ` +
        `"translation"), "say" (how to say it) and "means" (what that phrase means, in English). ` +
        respelt(other.name, other.code)
      : `When the new line is English: "translation" is the line itself, cleaned up, and "phrases" is []. `)
  );
}

// Whether the glasses can show it as written. Lens sends them plain and accented Latin letters and nothing
// else (`GlassesWire.text`), and their font has no Devanagari, Arabic, Hebrew, Thai or Korean at all.
export const drawable = (text) => !/[^\u0020-\u007e\u00a1-\u017f\u20ac\u2018-\u201e\u2010-\u2015\u2026]/.test(String(text ?? ""));

// A respelling made safe for the glasses: plain letters, hyphens and a little punctuation, nothing else.
export function plainSay(text) {
  return String(text ?? "")
    .normalize("NFD").replace(/\p{M}+/gu, "")
    .replace(/[\u2018\u2019\u02BC]/g, "'").replace(/[\u2010-\u2015]/g, "-").replace(/ß/g, "ss")
    .replace(/[^A-Za-z' ,.?!-]+/g, " ")
    .replace(/\s+/g, " ").replace(/ ([,.?!])/g, "$1").replace(/-{2,}/g, "-").trim();
}

const HINDI = ["है", "हैं", "नहीं", "क्या", "और", "मैं", "हूँ", "हूं", "था", "थी", "थे", "कहाँ", "कहां", "मुझे", "यह", "वह", "में", "को"];
const MARATHI = ["आहे", "आहेत", "आहात", "आहेस", "नाही", "काय", "आणि", "मी", "मला", "होता", "होती", "होते", "कुठे", "तुम्ही", "आम्ही", "हे", "ते"];

// Whether a rendering asked for in Marathi came in Hindi, or the other way round: by the small words only one
// of them has (and the letter ळ, which Hindi does not use). False for the other languages and when unsure.
export function wrongTongue(text, language) {
  if (language !== "hi" && language !== "mr") return false;
  const words = String(text ?? "").split(/[^\u0900-\u097F]+/u).filter(Boolean);
  const count = (list) => words.filter((word) => list.includes(word)).length;
  const hindi = count(HINDI);
  const marathi = count(MARATHI) + words.filter((word) => word.includes("ळ")).length;
  return language === "mr" ? hindi > marathi : marathi > hindi;
}

// What Claude answered, as { spoken, translation, phrases }: `spoken` is `language`, "en" or "none", and
// `phrases` is [{ text, say, means }] only for a line that was English and only when every phrase has all
// three; otherwise it is empty and the translation stands alone. Null when the answer is not that JSON at all.
// With `language` null any language may have been spoken: `spoken` is then whatever two or three letters came,
// and `language` its name as given.
export function sayParsed(reply, language) {
  const text = String(reply ?? "");
  const from = text.indexOf("{");
  const to = text.lastIndexOf("}");
  if (from < 0 || to < from) return null;
  let made;
  try {
    made = JSON.parse(text.slice(from, to + 1));
  } catch {
    return null;
  }
  if (!made || typeof made !== "object" || Array.isArray(made)) return null;
  const one = (value) => (typeof value === "string" ? value.replace(/\s+/g, " ").trim() : "");
  const code = typeof made.spoken === "string" ? made.spoken.trim().toLowerCase() : "";
  const spoken = (language ? [language, "en", "none"].includes(code) : /^[a-z]{2,4}$/.test(code)) ? code : "";
  const translation = one(made.translation) || one(made.translated);
  if (spoken === "none" || /^NONE\.?$/i.test(translation)) return { spoken: "none", translation: "", phrases: [] };
  if (!spoken || !translation) return null;
  let phrases = [];
  if (spoken === "en") {
    // The whole sentence respelled in one go is taken as one phrase.
    const given = Array.isArray(made.phrases) && made.phrases.length
      ? made.phrases
      : [{ text: translation, say: made.say_it ?? made.say, means: made.means }];
    phrases = given.map((phrase) => ({ text: one(phrase?.text), say: plainSay(phrase?.say ?? phrase?.say_it), means: one(phrase?.means) }));
    // Letters to say, for every phrase, or none of it is trusted.
    if (phrases.some((phrase) => !phrase.text || !/[A-Za-z]{2}/.test(phrase.say))) phrases = [];
  }
  return { spoken, translation, phrases, ...(language ? {} : { language: one(made.language) }) };
}

// How much the Translate page of the glasses shows: five lines of about 38 letters, the first part bright and
// the second dim under it. Two lines for what is written and three for how it is said, which runs longer.
export const LENS = { written: 76, say: 114, mark: "say: " };
const size = (text) => Buffer.byteLength(text, "utf8");

// A phrase too long for the lens, cut between words into pieces that fit: the same cut in what is written and
// in how it is said when they have a word each for each other, and by its meaning's share otherwise.
function pieces(phrase, fits) {
  if (fits([phrase])) return [phrase];
  const [text, say, means] = [phrase.text, phrase.say, phrase.means].map((part) => part.split(" ").filter(Boolean));
  if (say.length < 2) return [phrase];
  const half = Math.ceil(say.length / 2);
  const share = (words) => (words.length === say.length ? half : Math.ceil(words.length / 2));
  const halves = [
    { text: text.slice(0, share(text)).join(" "), say: say.slice(0, half).join(" "), means: means.slice(0, share(means)).join(" ") },
    { text: text.slice(share(text)).join(" "), say: say.slice(half).join(" "), means: means.slice(share(means)).join(" ") },
  ];
  return halves.flatMap((one) => pieces(one, fits));
}

// The phrases as what the glasses show, one screen after another: [{ top, under }], `top` bright and `under`
// dim. A language the glasses can draw is the words with "say: ..." under them; one they cannot is "say: ..."
// with what it means under it. Each screen holds as many whole phrases as fit, so a long sentence is read a
// part at a time and never cut short.
// Whether they can draw it is known for the four languages with rules of their own and otherwise seen from the
// words. With `say` false a language they can draw is shown as written only; one they cannot is still said.
export function sayCards(phrases, language, limits = LENS, { say: wanted = true } = {}) {
  const drawn = SAID[language]?.drawn ?? phrases.every((phrase) => drawable(phrase.text));
  const join = (parts) => parts.filter(Boolean).join(" ");
  const card = (group) => {
    const say = !wanted && drawn ? "" : limits.mark + join(group.map((phrase) => phrase.say));
    return drawn
      ? { top: join(group.map((phrase) => phrase.text)), under: say }
      : { top: say, under: join(group.map((phrase) => phrase.means)) };
  };
  const fits = (group) => {
    const made = card(group);
    return size(drawn ? made.top : made.under) <= limits.written && size(drawn ? made.under : made.top) <= limits.say;
  };
  const cards = [];
  let group = [];
  for (const phrase of phrases.flatMap((one) => pieces(one, fits))) {
    if (group.length && !fits([...group, phrase])) {
      cards.push(card(group));
      group = [];
    }
    group.push(phrase);
  }
  if (group.length) cards.push(card(group));
  return cards;
}
