import Foundation

/// PCM16 stereo, left application and right echo-processed microphone. Capture's
/// serial processing queue owns append. Both sources use the same host clock.
final class StereoWave: @unchecked Sendable {
    private let file: FileHandle
    private let origin: Int64
    private var extent: Int64 = 0
    let url: URL

    init(url: URL, origin: Int64) throws {
        self.url = url
        self.origin = origin
        try Self.header(bytes: 0).write(to: url, options: .withoutOverwriting)
        file = try FileHandle(forUpdating: url)
    }

    func append(_ chunk: SpeechAudioChunk) throws {
        let relative = chunk.startSample - origin
        let skip = Int(min(Int64(chunk.samples.count), max(0, -relative)))
        let count = chunk.samples.count - skip
        guard count > 0 else { return }
        let start = max(0, relative), end = start + Int64(count)
        guard end <= Int64(UInt32.max - 36) / 4 else { throw DeskError("WAV 已达到格式容量上限，请开始新一轮录音。") }
        let offset = UInt64(44 + start * 4)
        try file.seek(toOffset: offset)
        var data = try file.read(upToCount: count * 4) ?? Data()
        data.append(Data(repeating: 0, count: count * 4 - data.count))
        let lane = chunk.source == .application ? 0 : 1
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let samples = bytes.bindMemory(to: Int16.self)
            for index in 0..<count {
                let v = chunk.samples[skip + index]
                samples[index * 2 + lane] = Int16((max(-1, min(1, v.isFinite ? v : 0)) * 32767).rounded()).littleEndian
            }
        }
        try file.seek(toOffset: offset)
        try file.write(contentsOf: data)
        if end > extent {
            extent = end
            try file.seek(toOffset: 0)
            try file.write(contentsOf: Self.header(bytes: UInt32(extent * 4)))
        }
    }

    func finish() throws {
        try file.synchronize()
        try file.close()
        if extent == 0 { try FileManager.default.removeItem(at: url) }
    }

    private static func header(bytes: UInt32) -> Data {
        var data = Data()
        func tag(_ value: String) { data.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        tag("RIFF"); number(UInt32(36) + bytes); tag("WAVE"); tag("fmt "); number(UInt32(16))
        number(UInt16(1)); number(UInt16(2)); number(UInt32(16_000)); number(UInt32(64_000))
        number(UInt16(4)); number(UInt16(16)); tag("data"); number(bytes)
        return data
    }
}
