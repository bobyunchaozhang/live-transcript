import Foundation
import Testing
@testable import LiveTranscript

/// Independent modulated noises exercise waveform evidence without recordings or a model.
private func signal(seed: UInt32, count: Int) -> [Float] {
    var state = seed
    func noise() -> Float {
        state = 1_664_525 &* state &+ 1_013_904_223
        return Float(Int16(bitPattern: UInt16(truncatingIfNeeded: state >> 16))) / 32_768
    }
    var envelope: Float = 0, target: Float = 0
    return (0..<count).map { i in
        if i % 397 == 0 { target = 0.01 + abs(noise()) * 0.65 }
        envelope += 0.004 * (target - envelope)
        return noise() * envelope
    }
}

private func classify(playback: [Float]?, near: [Float], from: Double = 0.5, to: Double = 2.9) -> PlaybackLeakEvidence.Decision {
    let evidence = PlaybackLeakEvidence()
    // Deliberately split frames and deliver the microphone callback before the render callback.
    for start in stride(from: 0, to: near.count, by: 713) {
        let r = start..<min(near.count, start + 713)
        evidence.append(.init(source: .microphone, startSample: Int64(start), samples: Array(near[r])))
        if let playback {
            evidence.append(.init(source: .application, startSample: Int64(start), samples: Array(playback[r])))
        }
    }
    return evidence.decision(for: [
        .init(value: "a", index: 0, start: from, end: from + 0.08),
        .init(value: "b", index: 1, start: to - 0.08, end: to)
    ])
}

@Test func suppressesDelayedPlaybackAndRetainsIndependentQuietSpeech() {
    let count = 16_000 * 4
    let far = signal(seed: 19, count: count)
    let softVoice = signal(seed: 71, count: count).map { $0 * 0.1 }
    let leaked = (0..<count).map { i in i >= 480 ? far[i - 480] * 0.12 : 0 }
    #expect(classify(playback: far, near: leaked) == .omit)
    #expect(classify(playback: far, near: softVoice) == .keep)
    #expect(classify(playback: nil, near: softVoice) == .keep)
    #expect(classify(playback: far, near: zip(softVoice, leaked).map { $0 + $1 * 0.18 }) == .keep)
    var mixed = leaked
    let local = signal(seed: 235, count: count)
    for i in 20_000..<32_000 { mixed[i] += local[i] }
    #expect(classify(playback: far, near: mixed) != .omit)
    // Independent waves with an identical rhythm are insufficient evidence to discard text.
    let envelope = (0..<count).map { i in Float(0.55 + 0.45 * sin(Double(i) / 220)) }
    let rhythmicFar = zip(far, envelope).map(*)
    let rhythmicLocal = zip(softVoice, envelope).map(*)
    #expect(classify(playback: rhythmicFar, near: rhythmicLocal) != .omit)
}

@Test func reviewLabelsFollowTheLineIntoTheDisplayAndSavedMarkdown() async throws {
    var transcript = Transcript()
    transcript.apply(.init(source: .microphone, offset: 1, text: "第一句", isFinal: true))
    transcript.apply(.init(source: .microphone, offset: 2, text: "片段", isFinal: false, possiblePlayback: true))
    transcript.apply(.init(source: .microphone, offset: 2, text: "片段定稿", isFinal: true, possiblePlayback: true))
    transcript.apply(.init(source: .microphone, offset: 3, text: "下一句", isFinal: true))
    let headings = TranscriptPresentation.rows(for: transcript.lines).map(\.startsSource)
    #expect(headings == [true, true, true])
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let markdown = try MarkdownOutput(startedAt: .now, directory: directory)
    try await markdown.write(transcript.lines, revision: 1)
    let saved = try String(contentsOf: markdown.url, encoding: .utf8)
    let parts = saved.components(separatedBy: "## " + TranscriptPresentation.reviewHeading)
    try #require(parts.count == 2)
    #expect(parts[0].contains("下一句") && !parts[0].contains("片段定稿"))
    #expect(parts[1].contains("**麦克风轨（疑似串音，待核对）**") && parts[1].contains("片段定稿"))
}
