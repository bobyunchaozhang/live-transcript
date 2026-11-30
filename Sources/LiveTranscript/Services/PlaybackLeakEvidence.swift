import Accelerate
import Foundation

/// Acoustic evidence for a microphone hypothesis. This runs on the decoder worker, after WAV
/// capture. A quiet microphone by itself says nothing about who spoke.
final class PlaybackLeakEvidence {
    enum Decision { case keep, review, omit }
    private enum Window { case missing, quiet, independent, unmatched, matched(delay: Int?) }
    private struct Frame {
        let index: Int
        let power: Float
        let bands: SIMD8<Float>
        let trace: SIMD32<Float>
    }

    // Ten milliseconds on the common 16 kHz clock. Keep bounded acoustic features for delayed ASR updates.
    private static let size = 160
    private static let history = 12_000
    private final class Lane {
        var frames = [Frame?](repeating: nil, count: history)
        var lastFrame = -1
        private var pending = [Float]()
        private var expected: Int64?

        func append(_ chunk: SpeechAudioChunk) {
            var position = chunk.startSample
            var lower = 0
            if let expected, position < expected {
                lower = Int(min(expected - position, Int64(chunk.samples.count)))
                position += Int64(lower)
            }
            guard lower < chunk.samples.count else { return }
            if expected != position { pending.removeAll(keepingCapacity: true) }
            while lower < chunk.samples.count {
                let phase = Int(position % Int64(size))
                let count = min(size - phase, chunk.samples.count - lower)
                // A gap or a run can begin halfway through a frame. Never fill it with invented silence.
                if pending.count == phase {
                    pending.append(contentsOf: chunk.samples[lower..<(lower + count)])
                    if pending.count == size {
                        let index = Int(position / Int64(size))
                        frames[index % history] = Self.analyze(&pending, index: index)
                        lastFrame = index
                        pending.removeAll(keepingCapacity: true)
                    }
                }
                lower += count
                position += Int64(count)
            }
            expected = position
        }

        func at(_ i: Int) -> Frame? {
            guard i >= 0, let frame = frames[i % history], frame.index == i else { return nil }
            return frame
        }

        // Five octaves of a Haar filter bank. Tracking amplitude changes in several bands makes
        // an independent, softly spoken voice distinguishable from a delayed loudspeaker copy.
        private static func analyze(_ pcm: inout [Float], index: Int) -> Frame {
            var power: Float = 0
            for sample in pcm { power += sample * sample }
            var trace = SIMD32<Float>.zero
            var previous: Float = 0
            for bin in 0..<32 {
                let k = bin * 5
                let value = pcm[k] + pcm[k+1] + pcm[k+2] + pcm[k+3] + pcm[k+4]
                // Remove the low-frequency room tone before measuring waveform similarity.
                trace[bin] = bin == 0 ? 0 : value - previous
                previous = value
            }
            var bands = SIMD8<Float>.zero, count = size
            for band in 0..<5 {
                count /= 2
                var energy: Float = 0
                for i in 0..<count {
                    let a = pcm[2 * i], b = pcm[2 * i + 1]
                    let detail = (a - b) * 0.5
                    energy += detail * detail
                    pcm[i] = (a + b) * 0.5
                }
                bands[band] = sqrt(energy / Float(count))
            }
            return Frame(index: index, power: power / Float(size), bands: bands, trace: trace)
        }
    }

    private let playback = Lane(), microphone = Lane()
    private var cache = [Int: Window]()
    private var firstCached = 0

    func append(_ chunk: SpeechAudioChunk) {
        (chunk.source == .application ? playback : microphone).append(chunk)
    }

    func decision(for timing: [TimedTranscriptCharacter]) -> Decision {
        guard let first = timing.first?.start, let last = timing.last?.end,
              first.isFinite, last.isFinite, first >= 0, last >= first,
              last - first < Double(Self.history) / 100 - 1 else { return .keep }
        // The transducer's character times are coarser than an audio frame; check whole
        // 400 ms windows (200 ms hop) around the words. Never decide from a single match.
        let short = last - first < 0.55
        let start = max(0, Int(floor(first * 5)) - (short ? 2 : 1))
        let end = max(start + 1, Int(floor(last * 5)) + (short ? 1 : 0))
        var matched = 0, unmatched = 0, independent = 0, missing = 0
        var delays = [Int]()
        for i in start...end {
            switch window(i) {
            case .matched(let delay):
                matched += 1
                if let delay { delays.append(delay) }
            case .unmatched: unmatched += 1
            case .independent: independent += 1
            case .missing: missing += 1
            case .quiet: break
            }
        }
        guard matched >= 2, matched > unmatched / 3 else { return .keep }
        // Independently audible speech, a missing lane or a weak match always keeps the text.
        // Suppress only with repeated *waveform* agreement at the same acoustic delay.
        // Matching rhythms alone, or even a short real interjection, should leave text to review.
        if !short && independent == 0 && missing == 0 && matched >= 3 && unmatched <= 1,
           delays.contains(where: { anchor in delays.filter { abs($0 - anchor) <= 6 }.count >= max(2, (matched + 1) / 2) }) {
            return .omit
        }
        return independent <= 2 && matched >= independent * 2 ? .review : .keep
    }

    private func window(_ index: Int) -> Window {
        if let value = cache[index] { return value }
        let begin = index * 20
        guard min(playback.lastFrame, microphone.lastFrame) >= begin + 39 else { return .missing }
        let result = compare(at: begin)
        // Keep the cache bounded during a long uninterrupted recording.
        let oldest = max(0, (min(playback.lastFrame, microphone.lastFrame) - Self.history) / 20)
        if oldest > firstCached {
            if oldest - firstCached > Self.history / 20 { cache.removeAll(keepingCapacity: true) }
            else { for i in firstCached..<oldest { cache.removeValue(forKey: i) } }
            firstCached = oldest
        }
        if index >= firstCached { cache[index] = result }
        return result
    }

    private func compare(at begin: Int) -> Window {
        let width = 40
        var mic = [Frame]()
        var nearPower: Float = 0, farPower: Float = 0
        for i in begin..<(begin + width) {
            guard let m = microphone.at(i), let a = playback.at(i) else { return .missing }
            mic.append(m)
            nearPower += m.power
            farPower += a.power
        }
        // No evidence of acoustic playback. Substantial near-end energy is a veto.
        guard farPower > 0.000009 * Float(width), farPower > 6 * nearPower else {
            return nearPower > 0.00004 * Float(width) ? .independent : .quiet
        }
        guard nearPower > 1e-10 * Float(width) else { return .quiet }
        var nearSum = SIMD8<Float>.zero, nearSquared = SIMD8<Float>.zero
        for m in mic {
            nearSum += m.bands
            nearSquared += m.bands * m.bands
        }
        let nearVariance = nearSquared - nearSum * nearSum / Float(width)
        // A single physical lag must explain the envelopes in multiple frequency bands.
        for delay in -2...10 {
            var sum = SIMD8<Float>.zero, squared = SIMD8<Float>.zero, cross = SIMD8<Float>.zero
            var complete = true
            for (offset, m) in mic.enumerated() {
                guard let a = playback.at(begin + offset - delay) else { complete = false; break }
                sum += a.bands
                squared += a.bands * a.bands
                cross += m.bands * a.bands
            }
            guard complete else { continue }
            let covariance = cross - nearSum * sum / Float(width)
            let variance = (squared - sum * sum / Float(width)) * nearVariance
            var agreeing = 0
            for band in 0..<5 where covariance[band] > 0 && variance[band] > 1e-20 {
                if covariance[band] * covariance[band] > 0.62 * 0.62 * variance[band] { agreeing += 1 }
            }
            if agreeing >= 3 { return .matched(delay: waveformDelay(in: mic, beginningAt: begin)) }
        }
        return .unmatched
    }

    // Compare non-overlapping 200 ms pieces at 3.2 kHz. Search from -20 to +100 ms to
    // accommodate both device clocks and loudspeaker delay. Six samples are about 2 ms.
    private func waveformDelay(in mic: [Frame], beginningAt begin: Int) -> Int? {
        var near = [Float](), reference = [Float]()
        for frame in mic[10..<30] {
            withUnsafeBytes(of: frame.trace) { near.append(contentsOf: $0.bindMemory(to: Float.self)) }
        }
        for i in begin..<(begin + 32) {
            guard let frame = playback.at(i) else { return nil }
            withUnsafeBytes(of: frame.trace) { reference.append(contentsOf: $0.bindMemory(to: Float.self)) }
        }
        let count = near.count
        var nearPower: Float = 0
        vDSP_svesq(near, 1, &nearPower, vDSP_Length(count))
        var farPower: Float = 0
        vDSP_svesq(reference, 1, &farPower, vDSP_Length(count))
        var best: Float = 0.32 * 0.32
        var result: Int?
        reference.withUnsafeBufferPointer { far in
            guard let base = far.baseAddress else { return }
            for offset in 0...(reference.count - count) {
                var dot: Float = 0
                vDSP_dotpr(near, 1, base + offset, 1, &dot, vDSP_Length(count))
                let squaredCorrelation = dot * dot / max(1e-16, farPower * nearPower)
                if farPower > 1e-12 && squaredCorrelation > best {
                    best = squaredCorrelation
                    result = 320 - offset
                }
                if offset + count < reference.count {
                    farPower += far[offset + count] * far[offset + count] - far[offset] * far[offset]
                }
            }
        }
        return result
    }
}
