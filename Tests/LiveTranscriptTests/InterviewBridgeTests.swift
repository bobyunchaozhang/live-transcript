import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import LiveTranscript

// This capture source only exists in the test target. It never opens an input device.
private struct FilePairCapture: AudioCaptureInput {
    let folder: URL
    let second: Bool

    private func read(_ stem: String) throws -> [Float] {
        let url = folder.appendingPathComponent(stem + (second ? "2.wav" : ".wav"))
        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length)))
        try file.read(into: buffer)
        let samples = try #require(buffer.floatChannelData?.pointee)
        return Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
    }

    func start(microphoneID: String?, receiveMicrophone: @escaping @Sendable (AVAudioPCMBuffer, CMTime) -> Void,
               receiveApplication: @escaping @Sendable (AVAudioPCMBuffer, CMTime) -> Void,
               onError: @escaping @Sendable (any Error) -> Void) async throws {
        let near = try read("mandarin"), far = try read("english")
        let micStart = far.count + 8000
        let length = micStart + near.count + 8000
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let origin = CMClock.hostTimeClock.time
        for offset in stride(from: 0, to: length, by: 1600) {
            let count = min(1600, length - offset)
            func buffer(_ samples: [Float], from: Int) throws -> AVAudioPCMBuffer {
                let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(count)))
                pcm.frameLength = UInt32(count)
                let data = try #require(pcm.floatChannelData?.pointee)
                for k in 0..<count {
                    let j = offset + k - from
                    data[k] = samples.indices.contains(j) ? samples[j] : 0
                }
                return pcm
            }
            let time = origin + CMTime(value: Int64(offset), timescale: 16000)
            receiveApplication(try buffer(far, from: 0), time)
            receiveMicrophone(try buffer(near, from: micStart), time)
            try await Task.sleep(for: .milliseconds(100))
        }
    }
    func selectMicrophone(_ id: String?, completion: @escaping @Sendable (Result<Void, any Error>) -> Void) { completion(.success(())) }
    func stop() async {}
}

private let testEnv = ProcessInfo.processInfo.environment

// Invoked in a separate, cold-launched macOS test app. The only input is the file pair.
@Test(.enabled(if: testEnv["HUITING_COLD_TEST"] != nil))
@MainActor func captureAfterColdLaunch() async throws {
    let root = URL(fileURLWithPath: try #require(testEnv["HUITING_COLD_TEST"]))
    let key = try Data(contentsOf: root.appendingPathComponent("test-key"))
    let assets = SpeechAssets(root: URL(fileURLWithPath: try #require(testEnv["HUITING_ASR_TEST_ASSETS"])))
    let waves = URL(fileURLWithPath: try #require(testEnv["HUITING_ASR_TEST_WAVS"]))
    let book = InterviewAppointments(directory: root.appendingPathComponent("预约"))
    let desk = InterviewDesk(root: root.appendingPathComponent("录音"), key: { key }, appointments: book, factory: { take, _ in
        try #require(take.slot.id.hasPrefix("wake-"))
        let decoder = try await Task.detached { try BilingualDecoder(assets: assets) }.value
        let markdown = try MarkdownOutput(startedAt: .now, directory: take.directory, slot: take.slot)
        return LiveSession(decoder: decoder, origin: CMClock.hostTimeClock.time, markdown: markdown, take: take,
            captureInput: { FilePairCapture(folder: waves, second: false) }, permission: {})
    })
    desk.restoreAppointments()
    let slot = try #require(desk.selected)
    let end = try #require(slot.endsAt)
    try #require(desk.appointmentState()?.armed == true && Date.now < end)
    desk.checkClock()
    try #require(desk.automaticDeadline == end)
    while Date.now < end.addingTimeInterval(7) && desk.model?.phase != .idle {
        desk.checkClock()
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(Date.now >= end && desk.model?.phase == .idle)
    let run = try #require(desk.results.count == 1 ? desk.results.first : nil)
    try #require(run.state == "已保存" && run.waves.count == 1)
    let wave = try AVAudioFile(forReading: #require(URL(string: run.waves[0])))
    #expect(wave.fileFormat.channelCount == 2 && wave.length > 16000)
    let transcript = try String(contentsOf: #require(run.markdown.flatMap(URL.init(string:))), encoding: .utf8)
    #expect(transcript.contains("本机麦克风") && transcript.contains("应用音频"))
    #expect(transcript.contains("下午三点开会") && transcript.lowercased().contains("release is ready"))
    try Data("saved".utf8).write(to: root.appendingPathComponent("cold-saved"))
}

@Test(.enabled(if: testEnv["HUITING_BROWSER_FIXTURE"] != nil))
@MainActor func serveSyntheticWorkbench() async throws {
    let dir = URL(fileURLWithPath: try #require(testEnv["HUITING_BROWSER_FIXTURE"]), isDirectory: true)
    let assets = SpeechAssets(root: URL(fileURLWithPath: try #require(testEnv["HUITING_ASR_TEST_ASSETS"])))
    let waves = URL(fileURLWithPath: try #require(testEnv["HUITING_ASR_TEST_WAVS"]))
    let fm = FileManager.default
    let testTrash = dir.appendingPathComponent("trash", isDirectory: true)
    try fm.createDirectory(at: testTrash, withIntermediateDirectories: true)
    let appointments = InterviewAppointments(directory: dir.appendingPathComponent("appointments"), installWake: { _, _ in }, removeWake: { _ in })
    let dates = ISO8601DateFormatter()
    var clock = try #require(dates.date(from: "2027-01-01T00:00:00+08:00"))
    let key = try Data(contentsOf: dir.appendingPathComponent("test-key"))
    let desk = InterviewDesk(root: dir.appendingPathComponent("results"), key: { key }, appointments: appointments, now: { clock },
        trash: { try fm.moveItem(at: $0, to: testTrash.appendingPathComponent($0.lastPathComponent)) }, factory: { take, _ in
        guard ["synthetic-1","synthetic-2"].contains(take.slot.id) else { throw DeskError("仅限合成场次") }
        let decoder = try await Task.detached { try BilingualDecoder(assets: assets) }.value
        let markdown = try MarkdownOutput(startedAt: .now, directory: take.directory, slot: take.slot)
        return LiveSession(decoder: decoder, origin: CMClock.hostTimeClock.time, markdown: markdown, take: take,
                           captureInput: { FilePairCapture(folder: waves, second: take.slot.id == "synthetic-2") },
                           permission: {
            if fm.fileExists(atPath: dir.appendingPathComponent("deny-mic").path) { throw CaptureError.microphonePermission }
            if fm.fileExists(atPath: dir.appendingPathComponent("deny-system").path) { throw CaptureError.audioSystem(action: "创建系统音频采集", status: -1) }
        })
    })
    if let path = testEnv["HUITING_BROWSER_PAGE"] {
        try desk.importPage(URL(fileURLWithPath: path))
        try #require(desk.known.map(\.id) == ["synthetic-1", "synthetic-2"])
        try #require(desk.model == nil && desk.selected?.id == "synthetic-1" && desk.appointmentState()?.armed == false)
    }
    let port = UInt16(testEnv["HUITING_BROWSER_PORT"] ?? "") ?? LoopbackBridge.port
    let bridge = try LoopbackBridge(port: port, dispatch: desk.handle)
    bridge.start { message in Issue.record("Bridge: \(message)") }
    defer { bridge.stop() }
    let endpoint = ["port": Int(port), "pid": Int(ProcessInfo.processInfo.processIdentifier)]
    try JSONEncoder().encode(endpoint).write(to: dir.appendingPathComponent("ready"), options: .atomic)
    let until = Date().addingTimeInterval(420)
    while !fm.fileExists(atPath: dir.appendingPathComponent("done").path) && Date() < until {
        if let value = try? String(contentsOf: dir.appendingPathComponent("clock"), encoding: .utf8),
           let date = dates.date(from: value) { clock = date }
        desk.checkClock()
        // Simulates only the user's native pairing button. A browser request cannot approve itself.
        if let pair = desk.pending, fm.fileExists(atPath: dir.appendingPathComponent("approve").path),
           ["synthetic-1","synthetic-2"].contains(pair.slot.id) { desk.approve() }
        try await Task.sleep(for: .milliseconds(100))
    }
    await desk.model?.stopAndWait()
    #expect(fm.fileExists(atPath: dir.appendingPathComponent("done").path))
}

@Test func waveAlignmentAndIndependentLanes() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let wave = try StereoWave(url: url, origin: 100)
    try wave.append(.init(source: .microphone, startSample: 102, samples: [0.25, 0.5]))
    try wave.append(.init(source: .application, startSample: 101, samples: [1, -1]))
    try wave.finish()
    let file = try AVAudioFile(forReading: url)
    #expect(file.fileFormat.channelCount == 2 && file.length == 4)
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4))
    try file.read(into: pcm)
    let channels = try #require(pcm.floatChannelData)
    #expect(channels[0][1] > 0.99 && channels[0][2] < -0.99 && channels[0][3] == 0)
    #expect(channels[1][0] == 0 && channels[1][1] == 0 && abs(channels[1][3] - 0.5) < 0.001)
}

@Test @MainActor func sameNameSlotsAndUnwritableArchive() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let base = InterviewSlot(id: "fixture-1", name: "同名样例", start: "2027-01-06T10:00:00+08:00", end: "2027-01-06T11:00:00+08:00")
    let other = InterviewSlot(id: "fixture-2", name: base.name, start: base.start, end: base.end)
    let later = InterviewSlot(id: base.id, name: base.name, start: "2027-01-06T15:00:00+08:00", end: "2027-01-06T16:00:00+08:00")
    #expect(Set([base, other, later].map { $0.directory(in: root) }).count == 3)
    try Data("occupied".utf8).write(to: root, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: root) }
    let desk = InterviewDesk(root: root)
    try desk.select(base)
    #expect(throws: (any Error).self) { try desk.act("start") }
    #expect(desk.model == nil && desk.results.isEmpty)
    #expect(try String(contentsOf: root, encoding: .utf8) == "occupied")
}
