import Foundation

/// Sound on its way to the relay, packed to a quarter: IMA ADPCM, four bits a sample, in a WAV file
/// of the usual kind, which the relay undoes by itself and any older relay through ffmpeg. The
/// glasses send Lens the same kind of sound, so next to nothing is lost that was still there.
enum PackedSound {
    /// The bytes of a block: the first sample, where the step begins, and 504 codes.
    static let align = 256
    static let samplesInBlock = (align - 4) * 2 + 1
    static let head = 60

    private static let steps: [Int32] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107,
        118, 130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963,
        1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894,
        6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794,
        32767,
    ]
    private static let moves: [Int32] = [-1, -1, -1, -1, 2, 4, 6, 8]

    /// The same sound packed. What is not a plain WAV file of 16 kHz mono 16-bit samples comes
    /// back as it is, and so does what is packed already.
    static func packed(_ wav: Data) -> Data {
        guard let samples = plain(wav), !samples.isEmpty else { return wav }
        let blocks = (samples.count + samplesInBlock - 1) / samplesInBlock
        var file = Data(capacity: head + blocks * align)
        func put32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { file.append(contentsOf: $0) } }
        func put16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { file.append(contentsOf: $0) } }
        file.append(contentsOf: Array("RIFF".utf8)); put32(head - 8 + blocks * align)
        file.append(contentsOf: Array("WAVEfmt ".utf8)); put32(20); put16(0x11); put16(1)
        put32(16_000); put32(16_000 * align / samplesInBlock); put16(align); put16(4)
        put16(2); put16(samplesInBlock)
        file.append(contentsOf: Array("fact".utf8)); put32(4); put32(samples.count)
        file.append(contentsOf: Array("data".utf8)); put32(blocks * align)
        for block in 0..<blocks {
            pack(samples[(block * samplesInBlock)..<min((block + 1) * samplesInBlock, samples.count)], into: &file)
        }
        return file
    }

    /// The seconds of sound in a plain or a packed file, or 0 for anything else.
    static func seconds(_ file: Data) -> Double {
        let raw = [UInt8](file.prefix(head))
        if let count = plainCount(raw, file.count) { return Double(count) / 16_000 }
        guard raw.count == head, raw[20] == 0x11, raw[40...43].elementsEqual("fact".utf8) else { return 0 }
        return Double(word(raw, 48)) / 16_000
    }

    /// The samples of a plain or a packed file; none for anything else.
    static func samples(_ file: Data) -> [Int16] {
        if let samples = plain(file) { return samples }
        let raw = [UInt8](file)
        guard seconds(file) > 0, word(raw, 32) & 0xFFFF == align else { return [] }
        let blocks = stride(from: head, through: raw.count - align, by: align).lazy.map { GlassesAudio.IMA.undo(Array(raw[$0..<$0 + align])) ?? [] }
        return Array(blocks.joined().prefix(word(raw, 48)))
    }

    private static func word(_ raw: [UInt8], _ at: Int) -> Int {
        Int(raw[at]) | Int(raw[at + 1]) << 8 | Int(raw[at + 2]) << 16 | Int(raw[at + 3]) << 24
    }

    /// How many samples a plain file holds, by its first 44 bytes; nil if it is not one.
    private static func plainCount(_ raw: [UInt8], _ size: Int) -> Int? {
        guard raw.count >= 44, raw[0...3].elementsEqual("RIFF".utf8), raw[8...15].elementsEqual("WAVEfmt ".utf8),
              word(raw, 16) == 16, raw[20] == 1, raw[21] == 0, raw[22] == 1, raw[23] == 0, word(raw, 24) == 16_000, raw[34] == 16,
              raw[36...39].elementsEqual("data".utf8)
        else { return nil }
        return min(word(raw, 40), size - 44) / 2
    }

    private static func plain(_ wav: Data) -> [Int16]? {
        guard let count = plainCount([UInt8](wav.prefix(44)), wav.count) else { return nil }
        return wav.dropFirst(44).withUnsafeBytes { raw in
            (0..<count).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) }
        }
    }

    /// One code: the nearest the step can come to `sample`, and what that leaves behind.
    private static func code(_ sample: Int32, _ value: inout Int32, _ index: inout Int32) -> UInt8 {
        let step = steps[Int(index)]
        var left = sample - value
        var code: UInt8 = 0
        if left < 0 {
            code = 8
            left = -left
        }
        var by = step >> 3
        if left >= step { code |= 4; left -= step; by += step }
        if left >= step >> 1 { code |= 2; left -= step >> 1; by += step >> 1 }
        if left >= step >> 2 { code |= 1; by += step >> 2 }
        value = min(32767, max(-32768, code & 8 != 0 ? value - by : value + by))
        index = min(88, max(0, index + moves[Int(code & 7)]))
        return code
    }

    private static func pack(_ samples: ArraySlice<Int16>, into file: inout Data) {
        let first = Int32(samples.first ?? 0)
        let rest = samples.dropFirst()
        // The step the block begins with is the one that follows its first two milliseconds best.
        var best: (index: Int32, wrong: Int64) = (0, .max)
        for start in Int32(0)...88 {
            var (value, index, wrong) = (first, start, Int64(0))
            for sample in rest.prefix(32) {
                _ = code(Int32(sample), &value, &index)
                let off = Int64(Int32(sample) - value)
                wrong += off * off
                if wrong >= best.wrong { break }
            }
            if wrong < best.wrong { best = (start, wrong) }
        }
        withUnsafeBytes(of: Int16(first).littleEndian) { file.append(contentsOf: $0) }
        file.append(contentsOf: [UInt8(best.index), 0])
        var (value, index) = (first, best.index)
        var bytes = [UInt8](repeating: 0, count: align - 4)
        for at in 0..<(samplesInBlock - 1) {
            // After the last sample the block is filled up with the last value; the count leaves it out.
            let sample = at < rest.count ? Int32(rest[rest.startIndex + at]) : value
            bytes[at / 2] |= code(sample, &value, &index) << (at % 2 == 0 ? 0 : 4)
        }
        file.append(contentsOf: bytes)
    }
}
