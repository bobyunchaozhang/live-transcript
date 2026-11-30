import Foundation

/// A reservation exists only after the interviewer explicitly arms a verified slot.
/// Removing its ticket is the one-shot claim shared by cancel, manual and automatic starts.
struct InterviewAppointments {
    let directory: URL
    let installWake: (InterviewSlot, URL) throws -> Void
    let removeWake: (InterviewSlot) -> Void

    init(directory: URL = InterviewSlot.support.appendingPathComponent("预约", isDirectory: true),
         installWake: @escaping (InterviewSlot, URL) throws -> Void = InterviewWakeAgent.install,
         removeWake: @escaping (InterviewSlot) -> Void = InterviewWakeAgent.remove) {
        self.directory = directory
        self.installWake = installWake
        self.removeWake = removeWake
    }

    private func file(_ slot: InterviewSlot) -> URL { directory.appendingPathComponent(slot.identity + ".ticket") }

    func load(key: Data) throws -> [InterviewSlot: String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return [:] }
        var pending: [InterviewSlot: String] = [:]
        for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where url.pathExtension == "ticket" {
            let ticket = try String(contentsOf: url, encoding: .utf8)
            let slot = try InterviewSlot.verified(ticket, key: key)
            guard url.lastPathComponent == file(slot).lastPathComponent else { throw DeskError("本机预约与场次不符。") }
            pending[slot] = ticket
        }
        return pending
    }

    func arm(_ slot: InterviewSlot, ticket: String) throws {
        let fm = FileManager.default, target = file(slot)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // link() publishes complete contents and fails if another process has already booked this slot.
        let temporary = directory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: temporary) }
        try Data(ticket.utf8).write(to: temporary, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        try fm.linkItem(at: temporary, to: target)
        do { try installWake(slot, target) }
        catch { try? fm.removeItem(at: target); throw error }
    }

    @discardableResult func claim(_ slot: InterviewSlot) throws -> Bool {
        do { try FileManager.default.removeItem(at: file(slot)) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { return false }
        removeWake(slot)
        return true
    }
}

/// Each user-selected appointment has its own login-session job. Its only job is to open
/// this copy of the app at the absolute scheduled time, even when both UI windows are closed.
enum InterviewWakeAgent {
    private static let agents = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
    private static let domain = "gui/\(getuid())"
    static func label(_ slot: InterviewSlot) -> String { "local.huiting.InterviewRecorder.alarm." + slot.identity }

    private static func launchctl(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: data.prefix(400), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw DeskError("macOS 未能登记预约（\(message)）。请检查系统设置中的登录项与后台活动。")
        }
    }

    static func install(_ slot: InterviewSlot, ticketFile: URL) throws {
        try install(slot, ticketFile: ticketFile, launching: Bundle.main.bundleURL)
    }

    static func install(_ slot: InterviewSlot, ticketFile: URL, launching app: URL) throws {
        let helper = app.appendingPathComponent("Contents/Resources/wake_reserved_interview.sh")
        guard let start = slot.startsAt, let end = slot.endsAt,
              app.pathExtension == "app", FileManager.default.isReadableFile(atPath: helper.path)
        else { throw DeskError("请打开已安装的会听面试录音程序来预约。") }
        let fm = FileManager.default, name = label(slot)
        let url = agents.appendingPathComponent(name + ".plist")
        try fm.createDirectory(at: agents, withIntermediateDirectories: true)
        if fm.fileExists(atPath: url.path) { remove(slot) }
        let arguments = ["/bin/sh", helper.path, String(Int(start.timeIntervalSince1970)),
                         String(Int(end.timeIntervalSince1970)), ticketFile.path, app.path]
        let values: [String: Any] = ["Label": name, "ProgramArguments": arguments, "RunAtLoad": true]
        let encoded = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        try encoded.write(to: url, options: .atomic)
        do { try launchctl(["bootstrap", domain, url.path]) }
        catch { try? fm.removeItem(at: url); throw error }
    }

    static func remove(_ slot: InterviewSlot) {
        let name = label(slot), url = agents.appendingPathComponent(label(slot) + ".plist")
        try? FileManager.default.removeItem(at: url)
        try? launchctl(["bootout", domain + "/" + name])
    }
}
