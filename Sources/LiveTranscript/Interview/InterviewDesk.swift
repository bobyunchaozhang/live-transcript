import AppKit
import Foundation
import Observation

struct DeskRequest: Decodable, Sendable {
    let action, ticket, client: String
    let revision: String?
    var takeID: UUID?
}

struct AppointmentState: Encodable {
    let armed, canArm: Bool
    let message: String
}

struct DeskState: Encodable {
    let phase, message: String
    var revision: String?
    var files: [InterviewTake.ResultFiles] = []
    var appointment: AppointmentState?
}

@MainActor @Observable
final class InterviewDesk {
    typealias Factory = @MainActor (InterviewTake, @escaping @MainActor (String) -> Void) async throws -> any RecordingSession
    struct Pair {
        let slot: InterviewSlot
        let client: String
        let ticket: String
        let expires = Date().addingTimeInterval(90)
    }

    let root: URL
    private let key: () throws -> Data
    private let factory: Factory
    private let appointments: InterviewAppointments?
    private let now: () -> Date
    private let trash: (URL) throws -> Void
    private var tickets: [InterviewSlot: String] = [:]
    private var booked: [InterviewSlot: String] = [:]
    private var appointmentNotes: [InterviewSlot: String] = [:]
    private(set) var automaticDeadline: Date?
    @ObservationIgnored private var cutoff: Timer?
    @ObservationIgnored private var elapsedLimit: ContinuousClock.Instant?
    @ObservationIgnored private var activity: NSObjectProtocol?
    var bringForward: () -> Void = {}
    private(set) var model: RecorderModel?
    private(set) var selected: InterviewSlot?
    private(set) var known: [InterviewSlot] = []
    private(set) var pending: Pair?
    private var approved: String?
    private var take: InterviewTake?
    private var revision = UUID().uuidString
    private(set) var results: [InterviewTake.ResultFiles] = []
    var notice = ""
    var bridgeIssue = ""

    init(root: URL = InterviewSlot.archive, key: @escaping () throws -> Data = {
        try Data(contentsOf: InterviewSlot.support.appendingPathComponent("工作台密钥"))
    }, appointments: InterviewAppointments? = nil, now: @escaping () -> Date = { .now },
         trash: @escaping (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) },
         factory: @escaping Factory = LiveSession.prepare(take:onStatus:)) {
        self.root = root
        self.key = key
        self.factory = factory
        self.appointments = appointments
        self.now = now
        self.trash = trash
    }

    func select(_ slot: InterviewSlot) throws {
        guard slot != selected else { return }
        guard model?.phase == nil || model?.phase == .idle else { throw DeskError("请先停止当前场次，再切换人选。") }
        approved = nil
        pending = nil
        selected = slot
        if !known.contains(slot) { known.append(slot) }
        model = nil
        take = nil
        notice = ""
        revision = UUID().uuidString
        refreshFiles()
    }

    func selectDeviceCheck() throws {
        let now = Date()
        let date = ISO8601DateFormatter()
        date.timeZone = BeijingTime.zone
        let slot = InterviewSlot(id: "device-check", name: "设备试录", start: date.string(from: now),
                                 end: date.string(from: now.addingTimeInterval(3600)))
        try select(slot)
        notice = "请在经同意的测试会议中手动开始。可让两端先后各说一句，停止后回放核对。"
    }

    func selectTicket(_ ticket: String) throws {
        let slot = try InterviewSlot.verified(ticket, key: key())
        try select(slot)
        tickets[slot] = ticket
    }

    func importPage(_ url: URL) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "html" else { throw DeskError("请选择本地面试工作台 HTML。") }
        let html = try String(contentsOf: url, encoding: .utf8)
        let regex = try NSRegularExpression(pattern: #"data-rec-ticket="([A-Za-z0-9_.-]+)""#)
        let ns = html as NSString, secret = try key()
        var slots = [InterviewSlot](), verified = [InterviewSlot: String]()
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let ticket = ns.substring(with: match.range(at: 1))
            let slot = try InterviewSlot.verified(ticket, key: secret)
            if verified[slot] == nil { slots.append(slot) }
            verified[slot] = ticket
        }
        guard let first = slots.first else { throw DeskError("该页面没有已签名的录音入口，请用新版生成器构建。") }
        try select(first)
        tickets.merge(verified) { _, imported in imported }
        known = slots
    }

    func approve() {
        guard let pair = pending else { return }
        pending = nil
        guard pair.expires > .now else { notice = "连接请求已过期，请在工作台重试。"; return }
        do {
            try select(pair.slot)
            tickets[pair.slot] = pair.ticket
            approved = pair.client
            revision = UUID().uuidString
            notice = "已连接本场工作台。"
        } catch { notice = error.localizedDescription }
    }

    func decline() { pending = nil }
    func revoke() { approved = nil; pending = nil; notice = "网页控制已断开。" }

    func handle(_ req: DeskRequest) throws -> DeskState {
        guard UUID(uuidString: req.client) != nil else { throw DeskError("无效的页面会话。") }
        let slot = try InterviewSlot.verified(req.ticket, key: key())
        if pending?.expires ?? .distantFuture <= .now { pending = nil }
        if approved != req.client || selected != slot {
            if selected != slot && (model?.phase ?? .idle) != .idle {
                return DeskState(phase: "busy", message: "另一场正在录制或暂停，请回到原场次停止。")
            }
            if req.action == "pair" {
                if let pending, pending.client != req.client || pending.slot != slot {
                    return DeskState(phase: "unpaired", message: "会听另有待确认连接，请先在程序中处理。")
                }
                pending = Pair(slot: slot, client: req.client, ticket: req.ticket)
                bringForward()
            }
            let waiting = pending?.client == req.client && pending?.slot == slot
            return DeskState(phase: waiting ? "pairing" : "unpaired",
                             message: waiting ? "请在会听窗口核对姓名和配对码，再点允许。" : "请连接本场会听。")
        }
        if !["status", "pair"].contains(req.action) {
            guard req.revision == revision else { throw DeskError("录制状态已改变，请核对当前状态后重试。") }
            if req.action == "delete", let id = req.takeID {
                try deleteTake(id, for: slot)
            } else { try act(req.action) }
        }
        return snapshot()
    }

    func act(_ action: String) throws {
        guard let selected else { throw DeskError("请先选择面试场次。") }
        let phase = model?.phase ?? .idle
        switch (action, phase) {
        case ("arm", .idle):
            guard let appointments, let ticket = tickets[selected], let start = selected.startsAt,
                  now() < start, booked[selected] == nil else { throw DeskError("只可预约尚未开始的正式场次。") }
            try appointments.arm(selected, ticket: ticket)
            booked[selected] = ticket
            appointmentNotes[selected] = nil
            revision = UUID().uuidString
        case ("disarm", _):
            guard booked[selected] != nil else { throw DeskError("本场没有待执行的预约。") }
            _ = try claim(selected)
            appointmentNotes[selected] = "预约已取消。"
        case ("start", .idle):
            try preferManualIfDue(selected)
            try begin(selected)
        case ("pause", .recording), ("resume", .paused):
            model?.pauseOrResume()
        case ("stop", .preparing), ("stop", .recording), ("stop", .paused), ("stop", .resuming), ("stop", .pausing):
            defer { model?.stop() }
            try preferManualIfDue(selected)
        default: throw DeskError("当前状态不能执行这个操作。")
        }
    }

    private func begin(_ slot: InterviewSlot) throws {
        let next = try InterviewTake(slot: slot, root: root)
        let factory = self.factory
        let fresh = RecorderModel(prepareSession: { status in try await factory(next, status) })
        fresh.onPhaseChange = { [weak self] phase in self?.changed(phase) }
        model = fresh
        take = next
        notice = ""
        fresh.observeMicrophones()
        fresh.toggle()
    }

    func restoreAppointments() {
        guard let appointments, FileManager.default.fileExists(atPath: appointments.directory.path) else { return }
        do {
            booked = try appointments.load(key: key())
            tickets.merge(booked) { current, _ in current }
            let slots = booked.keys.sorted { $0.start < $1.start }
            if selected == nil, let first = slots.first { try select(first) }
            for slot in slots where !known.contains(slot) { known.append(slot) }
        } catch { notice = "读取预约失败：\(error.localizedDescription)" }
    }

    private func claim(_ slot: InterviewSlot) throws -> Bool {
        let claimed = try appointments?.claim(slot) == true
        booked[slot] = nil
        revision = UUID().uuidString
        return claimed
    }

    private func preferManualIfDue(_ slot: InterviewSlot) throws {
        if booked[slot] != nil, let start = slot.startsAt, now() >= start {
            _ = try claim(slot)
            appointmentNotes[slot] = "本场已手动录音，预约已结束。"
        }
    }

    func checkClock() {
        let current = now()
        if let deadline = automaticDeadline, current >= deadline || elapsedLimit.map({ .now >= $0 }) == true {
            model?.stop()
            // Let the previous automatic session flush before claiming a back-to-back booking.
            if (model?.phase ?? .idle) != .idle { return }
        }
        for slot in booked.keys.sorted(by: { $0.start < $1.start }) {
            guard let start = slot.startsAt, let end = slot.endsAt, current >= start else { continue }
            do {
                guard try claim(slot) else { continue }
                let launchTime = now()
                if launchTime >= end { appointmentNotes[slot] = "排期已结束，未启动录音。"; continue }
                guard (model?.phase ?? .idle) == .idle else {
                    appointmentNotes[slot] = selected == slot ? "本场已手动录音，预约已结束。" : "到点时另一场正在录音，本场预约已跳过。"
                    continue
                }
                try select(slot)
                setCutoff(min(end, launchTime.addingTimeInterval(3600)))
                appointmentNotes[slot] = "本场预约已执行。"
                try begin(slot)
            } catch {
                if take == nil { clearCutoff() }
                notice = "预约启动失败：\(error.localizedDescription)"
                appointmentNotes[slot] = notice
            }
        }
    }

    private func setCutoff(_ date: Date) {
        automaticDeadline = date
        elapsedLimit = ContinuousClock.now.advanced(by: .seconds(3600))
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "已预约的本地面试录音")
        let timer = Timer(fire: Date().addingTimeInterval(max(0, date.timeIntervalSince(now()))), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkClock() }
        }
        RunLoop.main.add(timer, forMode: .common)
        cutoff = timer
    }

    private func clearCutoff() {
        automaticDeadline = nil
        elapsedLimit = nil
        cutoff?.invalidate()
        cutoff = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
    }

    func appointmentState() -> AppointmentState? {
        guard let slot = selected, appointments != nil, tickets[slot] != nil, let start = slot.startsAt else { return nil }
        let armed = booked[slot] != nil
        let canArm = !armed && now() < start && (model?.phase ?? .idle) == .idle
        var message = appointmentNotes[slot] ?? (now() < start ? "本场尚未预约。" : "本场预约时间已过。")
        if armed { message = "已预约 \(BeijingTime.clock(start))（北京时间）。到点时若在手动录音，会保留手动录音。" }
        if let deadline = automaticDeadline { message = "自动录音将在 \(BeijingTime.clock(deadline))（北京时间）停止并保存。" }
        return AppointmentState(armed: armed, canArm: canArm, message: message)
    }

    func deleteTake(_ id: UUID, for slot: InterviewSlot) throws {
        guard slot == selected else { throw DeskError("场次已切换，请核对要删除的录音。") }
        refreshFiles()
        let matching = results.filter { $0.takeID == id && $0.canDelete }
        guard matching.count == 1, let result = matching.first, let url = URL(string: result.folder) else {
            throw DeskError("这轮录音尚未停止或已移走。")
        }
        let allowed = slot.directory(in: root.resolvingSymlinksInPath()).appendingPathComponent(result.name)
        guard url.isFileURL, url.resolvingSymlinksInPath().standardizedFileURL.path == allowed.standardizedFileURL.path,
              url.standardizedFileURL.path != take?.directory.standardizedFileURL.path else { throw DeskError("只能移走本场已结束的一轮录音。") }
        try trash(url)
        revision = UUID().uuidString
        notice = "这一轮的音频和文字稿已移到废纸篓。"
        refreshFiles()
    }

    private func changed(_ phase: RecorderModel.Phase) {
        revision = UUID().uuidString
        guard let take else { return }
        do {
            switch phase {
            case .recording: try take.mark("录制中")
            case .paused: try take.mark("已暂停")
            case .idle:
                clearCutoff()
                defer { self.take = nil }
                let files = InterviewTake.files(in: take.directory, active: true)
                if files?.waves.isEmpty ?? true {
                    notice = model?.issue ?? model?.diskIssue ?? "没有收到可保存的音频。"
                    if model?.lines.isEmpty != false {
                        try FileManager.default.removeItem(at: take.directory)
                    } else { try take.mark("缺少音频，需核对") }
                } else {
                    let issue = model?.diskIssue ?? model?.issue
                    try take.mark(issue == nil ? "已保存" : "录制中断，需核对")
                    notice = issue ?? "WAV 和 Markdown 已保存在本机。"
                }
                try preferManualIfDue(take.slot)
            default: break
            }
        } catch { notice = "保存状态出错：\(error.localizedDescription)" }
        refreshFiles()
    }

    func refreshFiles() {
        guard let selected else { results = []; return }
        let folders = (try? FileManager.default.contentsOfDirectory(at: selected.directory(in: root), includingPropertiesForKeys: nil)) ?? []
        results = folders.sorted { $0.lastPathComponent > $1.lastPathComponent }.compactMap {
            InterviewTake.files(in: $0, active: $0.standardizedFileURL == take?.directory.standardizedFileURL)
        }
    }

    func snapshot() -> DeskState {
        let phase = model?.phase ?? .idle
        let msg = model?.diskIssue ?? model?.issue ?? (phase == .idle ? (notice.isEmpty ? "可以开始录音。" : notice) : phase.title)
        return DeskState(phase: String(describing: phase), message: msg, revision: revision, files: results, appointment: appointmentState())
    }
}
