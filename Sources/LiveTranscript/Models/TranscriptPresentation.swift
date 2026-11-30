enum TranscriptPresentation {
    static let reviewHeading = "待核片段（疑似串音）"

    static func sections(for lines: [TranscriptLine]) -> (dialogue: [TranscriptLine], review: [TranscriptLine]) {
        (lines.filter { !$0.possiblePlayback }, lines.filter(\.possiblePlayback))
    }

    struct Row: Identifiable {
        let line: TranscriptLine
        let startsSource: Bool
        var id: TranscriptLine.ID { line.id }
    }

    static func rows(for lines: [TranscriptLine]) -> [Row] {
        var previous: String?
        return lines.sorted { $0.arrival < $1.arrival }.map { line in
            let startsSource = previous != line.sourceTitle
            previous = line.sourceTitle
            return Row(line: line, startsSource: startsSource)
        }
    }
}
