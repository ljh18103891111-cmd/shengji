import Foundation

public struct TimelineEntry: Identifiable {
    public let id: String
    public let date: Date
    public let timeEstimated: Bool
    public let offset: UInt64
    public let duration: TimeInterval
    public let recording: Recording?
}

public struct RecordingSession: Identifiable {
    public let id: String
    public let date: Date
    public let entries: [TimelineEntry]
    public let audioDuration: TimeInterval
    public let ended: Bool
    public let acknowledged: Int

    public static func build(_ recordings: [Recording]) -> [RecordingSession] {
        Dictionary(grouping: recordings) { "\($0.device.uuidString)/\($0.begin.session)" }
            .map { id, rows in
                let sorted = rows.sorted {
                    if $0.begin.offset == $1.begin.offset { return $0.begin.item < $1.begin.item }
                    return $0.begin.offset < $1.begin.offset
                }
                let start = sorted.first { $0.begin.kind == .start }
                let stop = sorted.last { $0.begin.kind == .stop }
                let anchor = start ?? sorted[0]
                let known = start.map { $0.begin.utc > 0 } ?? (anchor.begin.utc > 0)
                let anchorTime = known ? date(anchor.begin.utc) : anchor.received
                let base = anchorTime.addingTimeInterval(-seconds(anchor.begin.offset))
                let earliestReceipt = sorted.map(\.received).min() ?? anchor.received
                var cursor: UInt64 = 0
                var entries: [TimelineEntry] = []
                var audioDuration: TimeInterval = 0
                for row in sorted {
                    let begin = row.begin
                    let isSpan = begin.kind == .audio || begin.kind == .knownGap
                    if (isSpan || begin.kind == .stop), begin.offset > cursor {
                        entries.append(TimelineEntry(id: "\(id)/missing/\(cursor)", date: known
                            ? base.addingTimeInterval(seconds(cursor)) : row.received,
                            timeEstimated: !known, offset: cursor, duration: seconds(begin.offset - cursor),
                            recording: nil))
                        cursor = begin.offset
                    }
                    if isSpan { cursor = max(cursor, begin.offset + UInt64(begin.samples)) }
                    let duration = seconds(UInt64(begin.samples))
                    if begin.kind == .audio { audioDuration += duration }
                    let timestamp = known ? base.addingTimeInterval(seconds(begin.offset)) : row.received
                    entries.append(TimelineEntry(id: row.id, date: timestamp, timeEstimated: !known,
                                                 offset: begin.offset, duration: duration, recording: row))
                }
                return RecordingSession(id: id, date: known ? base : earliestReceipt, entries: entries,
                                        audioDuration: audioDuration, ended: stop != nil,
                                        acknowledged: sorted.filter(\.acknowledged).count)
            }.sorted { $0.date > $1.date }
    }

    private static func seconds(_ samples: UInt64) -> TimeInterval { Double(samples) / 16_000 }
    private static func date(_ utc: UInt64) -> Date { Date(timeIntervalSince1970: Double(utc) / 1_000) }
}
