import CoreMedia
import Foundation

@MainActor
protocol RecordingSession: AnyObject {
    var markdown: MarkdownOutput { get }

    func startAudio(
        microphoneID: String?,
        onUpdate: @escaping @Sendable (TranscriptUpdate) async -> Void,
        onError: @escaping @Sendable (any Error) -> Void
    ) async throws
    func selectMicrophone(_ id: String?, completion: @escaping @Sendable (Result<Void, any Error>) -> Void)
    func stopAudio() async throws
}

@MainActor
final class LiveSession: RecordingSession {
    let markdown: MarkdownOutput

    private let take: InterviewTake?
    private let decoder: BilingualDecoder
    private let origin: CMTime
    private var audio: LiveAudioRun?

    private let captureInput: () -> any AudioCaptureInput
    private let permission: () async throws -> Void

    init(decoder: BilingualDecoder, origin: CMTime, markdown: MarkdownOutput, take: InterviewTake?,
         captureInput: @escaping () -> any AudioCaptureInput = { AudioCaptureSession() },
         permission: @escaping () async throws -> Void = MicrophoneCapture.requestPermission) {
        self.captureInput = captureInput
        self.permission = permission
        self.take = take
        self.decoder = decoder
        self.origin = origin
        self.markdown = markdown
    }

    static func prepare(onStatus: @escaping @MainActor (String) -> Void) async throws -> any RecordingSession {
        try await prepare(take: nil, onStatus: onStatus)
    }

    static func prepare(take: InterviewTake?, onStatus: @escaping @MainActor (String) -> Void) async throws -> any RecordingSession {
        try await MicrophoneCapture.requestPermission()
        try Task.checkCancellation()
        onStatus("正在准备中英文识别…")
        let decoder = try await Task.detached(priority: .userInitiated) { try BilingualDecoder() }.value
        try Task.checkCancellation()
        let origin = CMClock.hostTimeClock.time
        let markdown = try MarkdownOutput(startedAt: .now, directory: take?.directory, slot: take?.slot)
        return LiveSession(decoder: decoder, origin: origin, markdown: markdown, take: take)
    }

    func startAudio(
        microphoneID: String?,
        onUpdate: @escaping @Sendable (TranscriptUpdate) async -> Void,
        onError: @escaping @Sendable (any Error) -> Void
    ) async throws {
        try await permission()
        try Task.checkCancellation()
        audio = try await LiveAudioRun.start(
            decoder: decoder, origin: origin, microphoneID: microphoneID, waveURL: take?.nextWave(), capture: captureInput(), onUpdate: onUpdate, onError: onError
        )
    }

    func selectMicrophone(_ id: String?, completion: @escaping @Sendable (Result<Void, any Error>) -> Void) {
        audio?.selectMicrophone(id, completion: completion)
    }

    func stopAudio() async throws {
        guard let audio else { return }
        defer { self.audio = nil }
        try await audio.stop()
    }
}
