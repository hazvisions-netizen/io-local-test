// A sentence or a piece that arrives twice is kept once.
//
// Lens sends again what it got no answer about, and an answer can be lost after the relay has done its work.
// So Lens gives each clip a name (?clip=), the lines made from it carry that name, and a clip that comes
// again while the first is still being listened to waits for it.

/** The name a clip came with, or "" when it has none or one that is not a name. */
export const clipName = (value) => (typeof value === "string" && /^[A-Za-z0-9-]{8,80}$/.test(value) ? value : "");

const busy = new Map();

/** Runs `work` for a clip, after any work on the same clip that is still going on, whether that went well or not. */
export async function inTurn(clip, work) {
  if (!clip) return work();
  const before = busy.get(clip);
  const mine = (async () => {
    await before?.catch(() => {});
    return work();
  })();
  busy.set(clip, mine);
  try {
    return await mine;
  } finally {
    if (busy.get(clip) === mine) busy.delete(clip);
  }
}

/** What the lines already kept from a clip say, or null when there are none. */
export function alreadyKept(segments, clip) {
  const lines = clip ? segments.filter((line) => line.clip === clip) : [];
  return lines.length ? lines.map((line) => line.text).join(" ") : null;
}
