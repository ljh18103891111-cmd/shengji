public enum JournalSummaryEvidence {
    public static func batches(_ lines: [String], limit: Int = 18_000) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = lines.startIndex
        var length = 0

        for (index, line) in lines.enumerated() {
            if index > start, length + 1 + line.count > limit {
                ranges.append(start..<index)
                start = index
                length = 0
            }
            length += line.count + (index == start ? 0 : 1)
        }

        if start < lines.endIndex { ranges.append(start..<lines.endIndex) }
        return ranges
    }

    public static func sourceNumber(for quote: String, suggested: Int, available: Set<Int>,
                                    text: (Int) -> String) -> Int? {
        let needle = normalizedQuote(quote)
        guard needle.count >= 4 else { return nil }

        func matches(_ number: Int) -> Bool {
            normalizedQuote(text(number)).contains(needle)
        }
        if available.contains(suggested), matches(suggested) { return suggested }
        return available.sorted().first(where: matches)
    }

    private static func normalizedQuote(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
