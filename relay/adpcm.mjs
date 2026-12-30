// Sound as Lens sends it: a WAV file of IMA ADPCM, four bits a sample, a quarter of the bytes of plain
// samples. It is undone here, in a millisecond or two, so a sentence need not wait for ffmpeg to start.
//
// Kept apart from the relay so it can be tested by itself.

const STEPS = [
  7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143, 157,
  173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707,
  1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635,
  13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
];
const MOVES = [-1, -1, -1, -1, 2, 4, 6, 8];

/** The parts of such a file, or null when it is anything else: then ffmpeg is asked, as for any recording. */
function partsOf(audio) {
  if (audio.length < 60 || audio.toString("latin1", 0, 4) !== "RIFF" || audio.toString("latin1", 8, 12) !== "WAVE") return null;
  let align = 0;
  let count = Infinity;
  for (let at = 12; at + 8 <= audio.length;) {
    const name = audio.toString("latin1", at, at + 4);
    const size = audio.readUInt32LE(at + 4);
    const from = at + 8;
    if (name === "data") return align ? { align, count, sound: audio.subarray(from, Math.min(from + size, audio.length)) } : null;
    if (from + size > audio.length) return null;
    if (name === "fmt ") {
      if (size < 16 || audio.readUInt16LE(from) !== 0x11 || audio.readUInt16LE(from + 2) !== 1 || audio.readUInt32LE(from + 4) !== 16000
        || audio.readUInt16LE(from + 14) !== 4) return null;
      align = audio.readUInt16LE(from + 12);
      if (align < 8 || align > 4096) return null;
    } else if (name === "fact" && size >= 4) count = audio.readUInt32LE(from);
    at = from + size + (size & 1);
  }
  return null;
}

/** Such a file as the plain 16 kHz mono WAV everything here works on, or null when it is not one. */
export function unpacked(audio) {
  const parts = partsOf(audio);
  if (!parts) return null;
  const { align, sound } = parts;
  const most = Math.ceil(sound.length / align) * ((align - 4) * 2 + 1);
  const out = Buffer.alloc(44 + most * 2);
  let end = 44;
  for (let block = 0; block + 4 <= sound.length; block += align) {
    let value = sound.readInt16LE(block);
    let index = Math.min(sound[block + 2], 88);
    end = out.writeInt16LE(value, end);
    const last = Math.min(block + align, sound.length);
    for (let at = block + 4; at < last; at += 1) {
      for (const code of [sound[at] & 15, sound[at] >> 4]) {
        const step = STEPS[index];
        const by = (step >> 3) + (code & 4 ? step : 0) + (code & 2 ? step >> 1 : 0) + (code & 1 ? step >> 2 : 0);
        value = Math.max(-32768, Math.min(32767, code & 8 ? value - by : value + by));
        index = Math.max(0, Math.min(88, index + MOVES[code & 7]));
        end = out.writeInt16LE(value, end);
      }
    }
  }
  // The last block is filled up with silence; the file says how many samples are sound.
  const bytes = Math.min(end - 44, parts.count * 2);
  out.write("RIFF", 0, "latin1");
  out.writeUInt32LE(36 + bytes, 4);
  out.write("WAVEfmt ", 8, "latin1");
  out.writeUInt32LE(16, 16);
  out.writeUInt16LE(1, 20);
  out.writeUInt16LE(1, 22);
  out.writeUInt32LE(16000, 24);
  out.writeUInt32LE(32000, 28);
  out.writeUInt16LE(2, 32);
  out.writeUInt16LE(16, 34);
  out.write("data", 36, "latin1");
  out.writeUInt32LE(bytes, 40);
  return out.subarray(0, 44 + bytes);
}
