import Foundation

actor MarkdownOutput {
    nonisolated let url: URL
    nonisolated let isInterview: Bool
    private let heading: String
    private var lastWrittenRevision = -1

    init(startedAt: Date, directory: URL? = nil, slot: InterviewSlot? = nil) throws {
        isInterview = slot != nil
        let destination = if let directory {
            directory
        } else {
            try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            .appending(path: "会听/转写", directoryHint: .isDirectory)
        }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        let fileDate = DateFormatter()
        fileDate.locale = Locale(identifier: "en_US_POSIX")
        fileDate.timeZone = BeijingTime.zone
        fileDate.dateFormat = "yyyy-MM-dd HHmmss"
        let suffix = UUID().uuidString.prefix(6)
        url = slot != nil ? destination.appendingPathComponent("文字稿.md") : destination.appending(path: "\(fileDate.string(from: startedAt))-\(suffix).md")

        let displayedDate = BeijingTime.dateAndTime(startedAt)
        let context = slot.map { "场次：" + $0.label + "\n- 候选人 ID：" + $0.id + "\n- 音频：同目录按序号排列的 WAV，左为应用音频，右为本机麦克风。暂停后的下一段单独保存。\n- " } ?? ""
        heading = "# 会听转写\n\n- \(context)开始时间：\(displayedDate)\n- 时间戳：北京时间（UTC+08:00）\n- 识别语言：中文、英文\n\n## 对话\n"
        try (heading + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    func write(_ lines: [TranscriptLine], revision: Int) throws {
        guard revision > lastWrittenRevision else { return }

        let sections = TranscriptPresentation.sections(for: lines)
        var markdown = heading + Self.entries(sections.dialogue)
        if !sections.review.isEmpty {
            markdown += "\n## \(TranscriptPresentation.reviewHeading)\n" + Self.entries(sections.review)
        }
        // A reader opening the file during a write sees one complete snapshot.
        try markdown.write(to: url, atomically: true, encoding: .utf8)
        lastWrittenRevision = revision
    }

    private static func entries(_ lines: [TranscriptLine]) -> String {
        lines.reduce(into: "") { result, line in
            let status = line.isFinal ? "" : "（待定稿）"
            result += "\n- `\(line.timestamp)` **\(line.sourceTitle)**\(status)  \n  \(escape(line.text))\n"
        }
    }

    private static func escape(_ text: String) -> String {
        let specials = "\\`*_{}[]<>()#+-.!|~&>"
        let flattened = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flattened.reduce(into: "") { escaped, character in
            if specials.contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
    }
}
