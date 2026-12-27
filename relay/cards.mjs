// Cards that come up by themselves: what kind one is, and making one fit the lens.

// The most characters a card may have. The prompt asks for this; `fitCard` sees to it.
export const CARD_MAX = 120;

// A card says what it is by how it starts: "To do:" is something someone took on or was asked to
// do, "Remember:" is a time, date or thing to keep in mind, and anything else is an answer, a fact,
// a correction or a question worth asking.
export function cardKind(text) {
  const start = String(text || "").trimStart();
  if (/^(to[\s-]?do|task)\s*:/i.test(start)) return "task";
  if (/^(remember|reminder)\s*:/i.test(start)) return "reminder";
  return "card";
}

// A card no longer than `max`, cut where a reader would pause: after the last whole sentence that
// fits, else before the last clause mark, else between two words. Never in the middle of a word.
export function fitCard(text, max = CARD_MAX) {
  const card = String(text || "").replace(/\s+/g, " ").trim();
  if (card.length <= max) return card;
  // One character more than fits, so a word or sentence that ends exactly at the limit is seen to end.
  const head = card.slice(0, max + 1);
  const least = Math.floor(max / 2);
  let sentence = -1;
  for (const match of head.matchAll(/[.!?](?=\s)/g)) sentence = match.index;
  if (sentence >= least) return head.slice(0, sentence + 1);
  let clause = -1;
  for (const match of head.matchAll(/[;,:](?=\s)|\s[-\u2013\u2014](?=\s)/g)) clause = match.index;
  if (clause >= least) return head.slice(0, clause).trimEnd();
  const space = head.lastIndexOf(" ");
  // One unbroken run of letters longer than the lens is wide: there is nowhere good to cut it.
  if (space <= 0) return card.slice(0, max);
  return head.slice(0, space).replace(/[\s,;:\u2013\u2014-]+$/, "");
}
