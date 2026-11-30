import CryptoKit
import Foundation
import Testing
@testable import LiveTranscript

@Test @MainActor func importingASignedLocalPageSelectsSlotsWithoutPairingOrRecording() throws {
    let fixture = AppointmentFixture(), desk = fixture.desk()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
    let start = fixture.now.addingTimeInterval(60)
    let a = fixture.slot("example-a", from: start, seconds: 600)
    let b = fixture.slot("example-b", from: start, seconds: 600)
    let url = fixture.root.appendingPathComponent("interviews.html")
    let tickets = try [a, a, b].map { try fixture.sign($0) }
    let html = tickets.map { "<article data-rec-ticket=\"\($0)\"></article>" }.joined()
    try html.write(to: url, atomically: true, encoding: .utf8)
    try desk.importPage(url)
    #expect(desk.known == [a, b] && desk.selected == a)
    #expect(fixture.starts.isEmpty && desk.appointmentState()?.armed == false)
    let request = DeskRequest(action: "start", ticket: tickets[0], client: UUID().uuidString, revision: nil, takeID: nil)
    #expect(try desk.handle(request).phase == "unpaired")
    try (html + "<article data-rec-ticket=\"invalid\"></article>").write(to: url, atomically: true, encoding: .utf8)
    #expect(throws: DeskError.self) { try desk.importPage(url) }
    #expect(desk.selected == a && desk.known == [a, b] && fixture.starts.isEmpty)
}

@MainActor
private final class AppointmentFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let key = Data(repeating: 0x51, count: 32)
    var now = Date(timeIntervalSince1970: 1_820_000_000)
    var starts = [InterviewSlot]()
    var book: InterviewAppointments {
        InterviewAppointments(directory: root.appendingPathComponent("预约"), installWake: { _, _ in }, removeWake: { _ in })
    }

    func slot(_ id: String = "fixture", from start: Date, seconds: Int) -> InterviewSlot {
        let date = ISO8601DateFormatter()
        date.timeZone = BeijingTime.zone
        return InterviewSlot(id: id, name: "合成场次", start: date.string(from: start),
                             end: date.string(from: start.addingTimeInterval(Double(seconds))))
    }

    func sign(_ slot: InterviewSlot) throws -> String {
        func base64(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let data = try JSONEncoder().encode(slot)
        return base64(data) + "." + base64(Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))))
    }

    func desk() -> InterviewDesk {
        InterviewDesk(root: root.appendingPathComponent("录音"), key: { self.key }, appointments: book, now: { self.now }, factory: { take, _ in
            self.starts.append(take.slot)
            let wave = try StereoWave(url: take.nextWave(), origin: 0)
            try wave.append(.init(source: .microphone, startSample: 0, samples: [0.1, 0.2]))
            try wave.finish()
            return TestRecordingSession(markdown: try MarkdownOutput(startedAt: self.now, directory: take.directory, slot: take.slot))
        })
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func explicitReservationSurvivesRelaunchAndCapsPausedRecording() async throws {
    let f = AppointmentFixture()
    defer { f.clean() }
    let start = f.now.addingTimeInterval(30), slot = f.slot(from: start, seconds: 7200)
    let ticket = try f.sign(slot)
    do {
        let original = f.desk()
        try original.selectTicket(ticket)
        #expect(original.appointmentState()?.canArm == true)
        #expect(try f.book.load(key: f.key).isEmpty)
        try original.act("arm")
        #expect(throws: (any Error).self) { try original.act("arm") }
        try original.act("disarm")
        #expect(try f.book.load(key: f.key).isEmpty)
        try original.act("arm")
    }
    let awake = f.desk(), duplicate = f.desk()
    for desk in [awake, duplicate] { desk.restoreAppointments(); desk.checkClock() }
    #expect(f.starts.isEmpty)
    f.now = start
    awake.checkClock(); duplicate.checkClock(); awake.checkClock()
    await awake.model?.waitForTransition()
    #expect(f.starts == [slot])
    #expect(awake.automaticDeadline == start.addingTimeInterval(3600))
    #expect(try f.book.load(key: f.key).isEmpty)
    try awake.act("pause"); await awake.model?.waitForTransition()
    f.now = start.addingTimeInterval(3599)
    awake.checkClock()
    #expect(awake.model?.phase == .paused)
    f.now = start.addingTimeInterval(3600)
    awake.checkClock(); await awake.model?.waitForTransition()
    #expect(awake.model?.phase == .idle && awake.automaticDeadline == nil)
    #expect(awake.results.count == 1 && awake.results.first?.state == "已保存")
    awake.checkClock(); duplicate.restoreAppointments(); duplicate.checkClock()
    #expect(f.starts == [slot])
    #expect(throws: (any Error).self) { try awake.act("arm") }
}

@Test @MainActor func manualTakesWinAndMayContinueBeyondSlotAndHour() async throws {
    let f = AppointmentFixture(); defer { f.clean() }
    let desk = f.desk(), start = f.now.addingTimeInterval(40)
    let slot = f.slot(from: start, seconds: 60)
    try desk.selectTicket(f.sign(slot)); try desk.act("arm")
    try desk.act("start"); await desk.model?.waitForTransition()
    try desk.act("stop"); await desk.model?.waitForTransition()
    #expect(desk.appointmentState()?.armed == true) // a completed pre-interview device check
    try desk.act("start"); await desk.model?.waitForTransition()
    try desk.act("pause"); await desk.model?.waitForTransition()
    f.now = start; desk.checkClock()
    #expect(desk.automaticDeadline == nil && desk.appointmentState()?.armed == false)
    f.now = start.addingTimeInterval(7200); desk.checkClock()
    #expect(desk.model?.phase == .paused && f.starts == [slot, slot])
    try desk.act("resume"); await desk.model?.waitForTransition()
    try desk.act("stop"); await desk.model?.waitForTransition()
    desk.checkClock()
    #expect(desk.results.count == 2 && f.starts == [slot, slot])
}

@Test @MainActor func adjacentReservationsFinishInOrderAndExpiredSlotStaysIdle() async throws {
    let f = AppointmentFixture(); defer { f.clean() }
    let desk = f.desk(), start = f.now.addingTimeInterval(5)
    let first = f.slot("fixture-a", from: start, seconds: 30)
    let second = f.slot("fixture-b", from: start.addingTimeInterval(30), seconds: 90)
    let expired = f.slot("fixture-c", from: start.addingTimeInterval(120), seconds: 30)
    for slot in [first, second, expired] { try desk.selectTicket(f.sign(slot)); try desk.act("arm") }
    f.now = start; desk.checkClock(); await desk.model?.waitForTransition()
    #expect(desk.automaticDeadline == first.endsAt)
    f.now = try #require(second.startsAt); desk.checkClock(); await desk.model?.waitForTransition()
    desk.checkClock(); await desk.model?.waitForTransition()
    #expect(desk.selected == second && f.starts == [first, second] && desk.automaticDeadline == second.endsAt)
    try desk.act("stop"); await desk.model?.waitForTransition()
    desk.checkClock()
    #expect(desk.model?.phase == .idle && f.starts.count == 2)
    f.now = try #require(expired.endsAt)
    let later = f.desk(); later.restoreAppointments(); later.checkClock()
    #expect(f.starts.count == 2 && later.model == nil && later.appointmentState()?.armed == false)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["HUITING_WAKE_PROBE"] != nil))
@MainActor func macOSLaunchAgentOpensClosedProbeAtReservedTime() async throws {
    let f = AppointmentFixture(); defer { f.clean() }
    let path = try #require(ProcessInfo.processInfo.environment["HUITING_WAKE_PROBE"])
    let probe = URL(fileURLWithPath: path)
    try #require(Bundle(url: probe)?.bundleIdentifier == "local.huiting.InterviewRecorder.WakeProbe")
    let opened = probe.deletingLastPathComponent().appendingPathComponent("opened")
    let start = Date().addingTimeInterval(7)
    let slot = f.slot("wake-" + UUID().uuidString, from: start, seconds: 25)
    let book = InterviewAppointments(directory: f.root.appendingPathComponent("预约"),
        installWake: { try InterviewWakeAgent.install($0, ticketFile: $1, launching: probe) },
        removeWake: InterviewWakeAgent.remove)
    let fm = FileManager.default
    try fm.createDirectory(at: f.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try f.key.write(to: f.root.appendingPathComponent("test-key"))
    let scratch = probe.deletingLastPathComponent()
    try Data(f.root.path.utf8).write(to: scratch.appendingPathComponent("capture-root"))
    do {
        let original = InterviewDesk(root: f.root.appendingPathComponent("录音"), key: { f.key }, appointments: book,
                                    factory: { _, _ in throw DeskError("预约进程不采集音频") })
        try original.selectTicket(f.sign(slot))
        try original.act("arm")
        #expect(original.model == nil)
    }
    defer { _ = try? book.claim(slot) }
    #expect(!fm.fileExists(atPath: opened.path))
    while Date() < start.addingTimeInterval(24) && !fm.fileExists(atPath: opened.path) {
        try await Task.sleep(for: .milliseconds(100))
    }
    let value = try String(contentsOf: opened, encoding: .utf8)
    let stamp = try #require(Double(value))
    #expect(stamp >= floor(start.timeIntervalSince1970) && stamp < start.timeIntervalSince1970 + 25)
    let done = scratch.appendingPathComponent("probe-exit")
    while Date() < start.addingTimeInterval(50) && !fm.fileExists(atPath: done.path) {
        try await Task.sleep(for: .milliseconds(200))
    }
    let exit = try String(contentsOf: done, encoding: .utf8)
    if exit != "0" {
        let log = (try? String(contentsOf: scratch.appendingPathComponent("cold.log"), encoding: .utf8)) ?? "唤起的测试程序失败"
        Issue.record("\(log)")
    }
    try #require(exit == "0")
    #expect(fm.fileExists(atPath: f.root.appendingPathComponent("cold-saved").path))
    #expect(try book.load(key: f.key).isEmpty)
}

@Test @MainActor func stoppedSyntheticTakeGoesToSystemTrashAndCanBePutBack() throws {
    let f = AppointmentFixture(); defer { f.clean() }
    let fm = FileManager.default, root = f.root.appendingPathComponent("录音")
    let slot = f.slot(from: f.now, seconds: 60)
    let take = try InterviewTake(slot: slot, root: root)
    let marker = Data("仅本次合成试录".utf8)
    try marker.write(to: take.directory.appendingPathComponent("文字稿.md"))
    let wave = try StereoWave(url: take.nextWave(), origin: 0)
    try wave.append(.init(source: .microphone, startSample: 0, samples: [0.1, 0.2]))
    try wave.finish()
    try take.mark("已保存")
    var trashed: NSURL?
    let desk = InterviewDesk(root: root, trash: { try fm.trashItem(at: $0, resultingItemURL: &trashed) })
    try desk.select(slot)
    let id = try #require(desk.results.first?.takeID)
    try desk.deleteTake(id, for: slot)
    #expect(desk.results.isEmpty && !fm.fileExists(atPath: take.directory.path))
    let target = try #require(trashed as URL?)
    let returned = try Data(contentsOf: target.appendingPathComponent("文字稿.md"))
    try #require(returned == marker && target.lastPathComponent.contains(id.uuidString))
    try fm.moveItem(at: target, to: take.directory)
    desk.refreshFiles()
    #expect(desk.results.first?.takeID == id && desk.results.first?.waves.count == 1)
}
