public enum TranscriptionPlan {
    public static let intervalSamples: UInt64 = 15 * 60 * 16_000
    public static let batchSamples: UInt64 = 48 * 16_000

    public struct Piece: Sendable {
        public let key: String
        public let samples: UInt32

        public init(item: UInt64, crc: UInt32, samples: UInt32) {
            key = "\(item):\(crc)"
            self.samples = samples
        }
    }

    public static func next(_ pieces: [Piece], saved: String?, flushTail: Bool) -> Range<Int>? {
        let savedKeys = saved?.split(separator: ",") ?? []
        let start = zip(pieces, savedKeys).prefix { $0.0.key == $0.1 }.count
        guard start < pieces.count else { return nil }

        let ready: Int
        if flushTail {
            ready = pieces.count
        } else {
            let total = pieces.reduce(UInt64.zero) { $0 + UInt64($1.samples) }
            let boundary = (total / intervalSamples) * intervalSamples
            guard boundary > 0 else { return nil }
            var samples: UInt64 = 0
            ready = pieces.firstIndex {
                samples += UInt64($0.samples)
                return samples >= boundary
            }.map { $0 + 1 } ?? pieces.count
        }
        guard start < ready else { return nil }

        var end = start
        var samples: UInt64 = 0
        while end < ready {
            let next = UInt64(pieces[end].samples)
            if end > start, samples + next > batchSamples { break }
            samples += next
            end += 1
        }
        return start..<end
    }
}
