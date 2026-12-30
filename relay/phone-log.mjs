// The phone's own journal (Lens: LinkJournal.swift), kept as phone-log.txt. Lens sends each line once, with the name of
// its journal and the number of the first line it sends, and goes on from the number in the answer. A Lens from before
// that sends the whole journal without a name; the file is then replaced, as it always was.
import fs from "node:fs";
import path from "node:path";

export const MOST_LINES = 4000;
const NAME = /^[0-9a-f]{8,32}$/;

export function keepPhoneLog(folder, body, journal = null, from = null) {
  const log = path.join(folder, "phone-log.txt"), state = path.join(folder, "phone-log.json");
  if (journal === null) {
    fs.writeFileSync(log, body, { mode: 0o600 });
    fs.rmSync(state, { force: true });
    return { bytes: body.length };
  }
  const first = /^\d{1,15}$/.test(from ?? "") ? Number(from) : NaN;
  if (!NAME.test(journal) || Number.isNaN(first)) return null;
  let had = null;
  try { had = JSON.parse(fs.readFileSync(state, "utf8")); } catch {}
  if (had?.journal !== journal || !Number.isSafeInteger(had.next)) had = null;

  const lines = body.toString().split("\n").filter(Boolean);
  // Sent before, and the answer was lost on the way: only what is new is written.
  const fresh = had ? lines.slice(Math.max(0, had.next - first)) : lines;
  if (had && first > had.next) fresh.unshift(`(${first - had.next} lines are missing here)`);
  const next = Math.max(had?.next ?? 0, first + lines.length);
  if (fresh.length) {
    let kept = [];
    try { kept = fs.readFileSync(log, "utf8").split("\n").filter(Boolean); } catch {}
    const all = [...kept, ...fresh].slice(-MOST_LINES);
    const made = `${log}.new`;
    fs.writeFileSync(made, all.join("\n") + "\n", { mode: 0o600 });
    fs.renameSync(made, log);
  }
  fs.writeFileSync(state, JSON.stringify({ journal, next }), { mode: 0o600 });
  return { bytes: body.length, next };
}
