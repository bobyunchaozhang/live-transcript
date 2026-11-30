import CryptoKit
import Foundation

struct DeskError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct InterviewSlot: Codable, Hashable {
    let id, name, start, end: String

    static let support = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/会听面试", isDirectory: true)
    static let archive = support.appendingPathComponent("录音", isDirectory: true)

    static func verified(_ ticket: String, key: Data) throws -> Self {
        let parts = ticket.split(separator: ".", omittingEmptySubsequences: false)
        let invalid = DeskError("场次凭据无效，请在生成工作台的 Mac 上打开正式资料。")
        guard key.count == 32, ticket.utf8.count <= 4096, parts.count == 2,
              let payload = decode64(parts[0]), let signature = decode64(parts[1]),
              HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: payload, using: SymmetricKey(data: key)),
              let slot = try? JSONDecoder().decode(Self.self, from: payload) else { throw invalid }
        let component = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard !slot.id.isEmpty, slot.id.utf8.count <= 240, !slot.id.hasPrefix("."),
              slot.id.unicodeScalars.allSatisfy(component.contains), !slot.name.isEmpty,
              !slot.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              [slot.start, slot.end].allSatisfy({ $0.hasSuffix("+08:00") && ISO8601DateFormatter().date(from: $0) != nil }),
              slot.start < slot.end else { throw invalid }
        return slot
    }

    private static func decode64(_ part: Substring) -> Data? {
        let s = String(part).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: s + String(repeating: "=", count: (4 - s.count % 4) % 4))
    }

    var label: String { "\(name) · \(start.prefix(10)) \(start.dropFirst(11).prefix(5))–\(end.dropFirst(11).prefix(5)) 北京时间" }

    var identity: String {
        SHA256.hash(data: Data([id, start, end].joined(separator: "\n").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    var startsAt: Date? { ISO8601DateFormatter().date(from: start) }
    var endsAt: Date? { ISO8601DateFormatter().date(from: end) }

    func directory(in root: URL) -> URL {
        let time = start.dropFirst(11).prefix(8).replacingOccurrences(of: ":", with: "")
        return root.appendingPathComponent(String(start.prefix(10)), isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("\(time)-\(identity.prefix(16))", isDirectory: true)
    }
}

struct InterviewTake {
    let directory: URL
    let slot: InterviewSlot

    init(slot: InterviewSlot, root: URL) throws {
        self.slot = slot
        let parent = slot.directory(in: root)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let stamp = BeijingTime.dateAndTime(.now).prefix(19).replacingOccurrences(of: ":", with: "-")
        directory = parent.appendingPathComponent("\(stamp) \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try mark("准备中")
    }

    func mark(_ state: String) throws {
        try Data(state.utf8).write(to: directory.appendingPathComponent("状态.txt"), options: .atomic)
    }

    func nextWave() -> URL {
        let clock = BeijingTime.clock(.now).replacingOccurrences(of: ":", with: "-")
        let count = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { $0.hasSuffix(".wav") }.count
        return directory.appendingPathComponent(String(format: "%03d", count + 1) + "-\(clock)-\(UUID().uuidString.prefix(8)).wav")
    }

    struct ResultFiles: Codable {
        let name, state, folder: String
        let takeID: UUID?
        let canDelete: Bool
        let markdown: String?
        let waves: [String]
    }

    static func files(in directory: URL, active: Bool) -> ResultFiles? {
        let fm = FileManager.default
        guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return nil }
        let waves = urls.filter { $0.pathExtension == "wav" && ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 44 }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let md = urls.first { $0.lastPathComponent == "文字稿.md" }
        guard !waves.isEmpty || md != nil else { return nil }
        var state = (try? String(contentsOf: directory.appendingPathComponent("状态.txt"), encoding: .utf8)) ?? "需核对"
        if !active && ["准备中", "录制中", "已暂停"].contains(state) { state = "上次意外中断，需核对" }
        let leaf = directory.lastPathComponent
        let id = leaf.count == 56 && leaf.dropFirst(19).first == " " ? UUID(uuidString: String(leaf.suffix(36))) : nil
        return ResultFiles(name: leaf, state: state, folder: directory.absoluteString, takeID: id, canDelete: !active && id != nil,
                           markdown: md?.absoluteString, waves: waves.map(\.absoluteString))
    }
}
