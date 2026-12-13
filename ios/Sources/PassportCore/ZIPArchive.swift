import Foundation

public enum ZIPArchive {
    public struct Entry: Sendable {
        public let path: String
        public let source: URL

        public init(path: String, source: URL) {
            self.path = path
            self.source = source
        }
    }

    public static func write(_ entries: [Entry], to url: URL) throws {
        guard entries.count <= Int(UInt16.max) else { throw tooLarge() }
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard fm.createFile(atPath: url.path, contents: nil) else {
            throw WireError.invalid("无法创建 ZIP 档案")
        }
        var succeeded = false
        defer {
            if !succeeded { try? fm.removeItem(at: url) }
        }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        var central = Data()
        for entry in entries {
            let name = Data(entry.path.utf8)
            let bytes = try Data(contentsOf: entry.source, options: .mappedIfSafe)
            guard let nameLength = UInt16(exactly: name.count), let size = UInt32(exactly: bytes.count),
                  let offset = UInt32(exactly: try output.offset()) else { throw tooLarge() }
            let crc = CRC32.compute(bytes)
            let (dosTime, dosDate) = dosTimestamp(for: entry.source)

            // Compression method 0 (STORE): optimal for already-compressed Ogg Opus files.
            var metadata = Data()
            metadata.put(UInt16(20))
            metadata.put(UInt16(0x0800))
            metadata.put(UInt16(0))
            metadata.put(dosTime)
            metadata.put(dosDate)
            metadata.put(crc)
            metadata.put(size)
            metadata.put(size)
            metadata.put(nameLength)
            metadata.put(UInt16(0))

            var local = Data()
            local.put(UInt32(0x04034b50))
            local.append(metadata)
            local.append(name)
            try output.write(contentsOf: local)
            try output.write(contentsOf: bytes)

            central.put(UInt32(0x02014b50))
            central.put(UInt16(20))
            central.append(metadata)
            central.put(UInt16(0))
            central.put(UInt16(0))
            central.put(UInt16(0))
            central.put(UInt32(0))
            central.put(offset)
            central.append(name)
        }
        guard let centralOffset = UInt32(exactly: try output.offset()),
              let centralSize = UInt32(exactly: central.count) else { throw tooLarge() }

        try output.write(contentsOf: central)
        var end = Data()
        end.put(UInt32(0x06054b50))
        end.put(UInt16(0))
        end.put(UInt16(0))
        end.put(UInt16(entries.count))
        end.put(UInt16(entries.count))
        end.put(centralSize)
        end.put(centralOffset)
        end.put(UInt16(0))
        try output.write(contentsOf: end)
        try output.synchronize()
        succeeded = true
    }

    private static func dosTimestamp(for url: URL) -> (UInt16, UInt16) {
        guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else {
            return (0, 0x0021)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard let year = c.year, year >= 1980, year <= 2107,
              let month = c.month, let day = c.day,
              let hour = c.hour, let minute = c.minute, let second = c.second else {
            return (0, 0x0021)
        }
        let dosTime = UInt16((hour << 11) | (minute << 5) | (second >> 1))
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }

    private static func tooLarge() -> WireError { .invalid("档案超出 ZIP 容量，请分批导出") }
}

private extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) {
        var bytes = value.littleEndian
        Swift.withUnsafeBytes(of: &bytes) { append(contentsOf: $0) }
    }
}
