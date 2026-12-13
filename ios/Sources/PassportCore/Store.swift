import Darwin
import Foundation
import SQLite3

public struct Recording: Identifiable, Sendable {
    public let device: UUID
    public let begin: Begin
    public let received: Date
    public let acknowledged: Bool
    public let audio: URL?
    public let marked: Bool

    public var id: String { "\(device.uuidString)/\(begin.item)" }
}

public struct StorageSummary: Sendable, Equatable {
    public let audioBytes: Int64
    public let audioSegments: Int
    public let sessionCount: Int
    public let demoSegments: Int

    public init(audioBytes: Int64, audioSegments: Int, sessionCount: Int, demoSegments: Int) {
        self.audioBytes = audioBytes
        self.audioSegments = audioSegments
        self.sessionCount = sessionCount
        self.demoSegments = demoSegments
    }
}

public enum StoreError: LocalizedError, Sendable {
    case full
    case failure(String)
    public var errorDescription: String? {
        switch self {
        case .full: return "iPhone 可用存储空间不足，卡片保留待同步条目"
        case let .failure(message): return message
        }
    }
}

// Used only on the owning serial queue. The ACK outbox lives in the recording row.
public final class RecordingStore {
    private let root: URL
    private let audio: URL
    private let staging: URL
    private let db: OpaquePointer
    private let files = FileManager.default
    private let reserve: Int64
    private let hasFTS5: Bool

    public init(root: URL, reserve: Int64 = 16 * 1024 * 1024) throws {
        self.root = root
        self.reserve = reserve
        audio = root.appendingPathComponent("Audio", isDirectory: true)
        staging = root.appendingPathComponent("Incoming", isDirectory: true)
        for directory in [root, audio, staging] {
            try Self.prepareDirectory(directory)
        }
        var excludedRoot = root
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? excludedRoot.setResourceValues(resourceValues)

        let path = root.appendingPathComponent("Recordings.sqlite").path
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard result == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw StoreError.failure("无法打开录音数据库（\(result)）")
        }
        db = handle
        sqlite3_busy_timeout(db, 2_000)

        var ftsAvailable = false
        do {
            try Self.exec(db, "PRAGMA journal_mode=WAL")
            try Self.exec(db, "PRAGMA synchronous=FULL")
            try Self.exec(db, "PRAGMA fullfsync=ON")
            try Self.exec(db, """
                CREATE TABLE IF NOT EXISTS recording (
                    device TEXT NOT NULL, item TEXT NOT NULL, begin BLOB NOT NULL,
                    received REAL NOT NULL, ack INTEGER NOT NULL DEFAULT 0, marked INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (device, item)
                )
                """)
            try Self.exec(db, "CREATE INDEX IF NOT EXISTS pending_ack ON recording(device, ack, received)")
            try Self.exec(db, """
                CREATE TABLE IF NOT EXISTS transcript_index (
                    doc_id INTEGER PRIMARY KEY AUTOINCREMENT,
                    id TEXT NOT NULL UNIQUE,
                    session TEXT NOT NULL,
                    date_ts REAL NOT NULL,
                    text TEXT NOT NULL
                )
                """)
            try Self.exec(db, "CREATE INDEX IF NOT EXISTS transcript_index_session ON transcript_index(session)")
            try Self.exec(db, "CREATE INDEX IF NOT EXISTS transcript_index_date ON transcript_index(date_ts DESC)")
            let ftsSQL = """
                CREATE VIRTUAL TABLE IF NOT EXISTS transcript_fts USING fts5(
                    id UNINDEXED, session UNINDEXED, date_ts UNINDEXED, text, tokenize='unicode61'
                )
                """
            if (try? Self.exec(db, ftsSQL)) != nil {
                ftsAvailable = true
            }
            for url in try files.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
                try files.removeItem(at: url)
            }
        } catch {
            sqlite3_close(db)
            throw error
        }
        hasFTS5 = ftsAvailable
    }

    deinit { sqlite3_close(db) }

    public func recordings() throws -> [Recording] {
        try query("SELECT device,item,begin,received,ack,marked FROM recording ORDER BY received DESC", [])
    }

    public func pendingACKs(device: UUID) throws -> [UInt64] {
        try query("""
            SELECT device,item,begin,received,ack,marked FROM recording
            WHERE device=? AND ack=0 ORDER BY received,item
            """, [device.uuidString]).compactMap { record in
            if let audio = record.audio, !hasAudio(audio, length: record.begin.length) { return nil }
            return record.begin.item
        }
    }

    public func confirmACK(device: UUID, item: UInt64) throws {
        try run("UPDATE recording SET ack=1 WHERE device=? AND item=? AND ack=0", [device.uuidString, String(item)])
    }

    public func setMarked(device: UUID, item: UInt64, marked: Bool) throws {
        let value = marked ? 1 : 0
        try run("UPDATE recording SET marked=\(value) WHERE device=? AND item=?", [device.uuidString, String(item)])
    }

    public func storageSummary(demoDevice: UUID? = nil) throws -> StorageSummary {
        let rows = try recordings()
        var audioBytes: Int64 = 0
        var audioSegments = 0
        var demoSegments = 0
        var sessions = Set<String>()

        for row in rows {
            sessions.insert("\(row.device.uuidString)/\(row.begin.session)")
            if row.begin.kind == .audio {
                if let demoDevice, row.device == demoDevice {
                    demoSegments += 1
                }
                if let url = row.audio,
                   let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    audioBytes += Int64(size)
                    audioSegments += 1
                }
            }
        }
        return StorageSummary(audioBytes: audioBytes, audioSegments: audioSegments,
                              sessionCount: sessions.count, demoSegments: demoSegments)
    }

    public func deleteSession(device: UUID, session: UInt64) throws {
        let rows = try query("""
            SELECT device,item,begin,received,ack,marked FROM recording WHERE device=?
            """, [device.uuidString])
        let matching = rows.filter { $0.begin.session == session }
        let sessionKey = "\(device.uuidString)/\(session)"

        try transaction {
            for row in matching {
                try run("DELETE FROM recording WHERE device=? AND item=?", [device.uuidString, String(row.begin.item)])
            }
            if hasFTS5 {
                try run("""
                    DELETE FROM transcript_fts
                    WHERE rowid IN (SELECT doc_id FROM transcript_index WHERE session=?)
                    """, [sessionKey])
            }
            try run("DELETE FROM transcript_index WHERE session=?", [sessionKey])
        }

        for row in matching {
            if let url = row.audio, files.fileExists(atPath: url.path) {
                try files.removeItem(at: url)
            }
        }
    }

    public func deleteDevice(device: UUID) throws {
        let deviceKey = device.uuidString
        let sessionPrefix = deviceKey + "/%"

        try transaction {
            try run("DELETE FROM recording WHERE device=?", [deviceKey])
            if hasFTS5 {
                try run("""
                    DELETE FROM transcript_fts
                    WHERE rowid IN (SELECT doc_id FROM transcript_index WHERE session=? OR session LIKE ?)
                    """, [deviceKey, sessionPrefix])
            }
            try run("DELETE FROM transcript_index WHERE session=? OR session LIKE ?", [deviceKey, sessionPrefix])
        }

        let folder = audio.appendingPathComponent(deviceKey, isDirectory: true)
        if files.fileExists(atPath: folder.path) {
            try files.removeItem(at: folder)
        }
    }

    public func deleteAudioOlderThan(days: Int) throws -> Int {
        guard days >= 0 else { return 0 }
        let cutoff = Date().addingTimeInterval(-TimeInterval(days) * 86_400)
        var removed = 0
        for row in try recordings() where row.begin.kind == .audio {
            guard let url = row.audio else { continue }
            let recordDate: Date
            if row.begin.utc > 0 {
                recordDate = min(Date(timeIntervalSince1970: Double(row.begin.utc) / 1_000), row.received)
            } else {
                recordDate = row.received
            }
            guard recordDate < cutoff, files.fileExists(atPath: url.path) else { continue }
            try files.removeItem(at: url)
            removed += 1
        }
        return removed
    }

    public func insertLocal(_ begin: Begin, device: UUID, audioData: Data?) throws {
        try begin.validate()
        if let audioData {
            guard begin.kind == .audio, UInt32(audioData.count) == begin.length else {
                throw StoreError.failure("本地音频长度与元数据不一致")
            }
            try ensureSpace(for: UInt32(audioData.count))
            let staged = try incoming()
            do {
                try staged.handle.write(contentsOf: audioData)
                try staged.sync()
                let target = audioURL(device, begin.item)
                try Self.prepareDirectory(target.deletingLastPathComponent())
                try Self.syncDirectory(audio)
                if rename(staged.url.path, target.path) != 0 { throw Self.posixError() }
                try Self.syncDirectory(target.deletingLastPathComponent())
            } catch {
                throw storageError(error)
            }
        }

        let encoded = try JSONEncoder().encode(begin)
        let sql = """
            INSERT INTO recording(device,item,begin,received,ack) VALUES(?,?,?,?,1)
            ON CONFLICT(device,item) DO UPDATE SET begin=excluded.begin, received=excluded.received, ack=1
            """
        try statement(sql) { statement in
            try bind([device.uuidString, String(begin.item)], to: statement)
            try encoded.withUnsafeBytes {
                try check(sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32($0.count), Self.transient))
            }
            try check(sqlite3_bind_double(statement, 4, Date().timeIntervalSince1970))
            try check(sqlite3_step(statement), expected: SQLITE_DONE)
        }
    }

    public func nextLocalIDs(device: UUID) throws -> (item: UInt64, session: UInt64) {
        let rows = try query("""
            SELECT device,item,begin,received,ack,marked FROM recording WHERE device=?
            """, [device.uuidString])
        var maxItem: UInt64 = 0
        var maxSession: UInt64 = 0
        for row in rows {
            if row.begin.item > maxItem { maxItem = row.begin.item }
            if row.begin.session > maxSession { maxSession = row.begin.session }
        }
        return (item: maxItem + 1, session: maxSession + 1)
    }

    public func indexTranscripts(_ rows: [(id: String, session: String, date: Date, text: String)]) throws {
        guard !rows.isEmpty else { return }
        try transaction {
            try statement("SELECT doc_id FROM transcript_index WHERE id=?") { lookupStmt in
                try statement("INSERT INTO transcript_index(id,session,date_ts,text) VALUES(?,?,?,?)") { insertIndexStmt in
                    try statement("UPDATE transcript_index SET session=?, date_ts=?, text=? WHERE doc_id=?") { updateIndexStmt in
                        var deleteFTSStmt: OpaquePointer?
                        var insertFTSStmt: OpaquePointer?
                        if hasFTS5 {
                            try check(sqlite3_prepare_v2(db, "DELETE FROM transcript_fts WHERE rowid=?", -1, &deleteFTSStmt, nil))
                            try check(sqlite3_prepare_v2(db, "INSERT INTO transcript_fts(rowid,id,session,date_ts,text) VALUES(?,?,?,?,?)", -1, &insertFTSStmt, nil))
                        }
                        defer {
                            sqlite3_finalize(deleteFTSStmt)
                            sqlite3_finalize(insertFTSStmt)
                        }

                        for row in rows {
                            sqlite3_reset(lookupStmt)
                            sqlite3_clear_bindings(lookupStmt)
                            try check(sqlite3_bind_text(lookupStmt, 1, row.id, -1, Self.transient))
                            let step = sqlite3_step(lookupStmt)
                            let existingDocID: Int64?
                            if step == SQLITE_ROW {
                                existingDocID = sqlite3_column_int64(lookupStmt, 0)
                            } else {
                                try check(step, expected: SQLITE_DONE)
                                existingDocID = nil
                            }

                            let docID: Int64
                            let timestamp = row.date.timeIntervalSince1970
                            if let existingDocID {
                                sqlite3_reset(updateIndexStmt)
                                sqlite3_clear_bindings(updateIndexStmt)
                                try check(sqlite3_bind_text(updateIndexStmt, 1, row.session, -1, Self.transient))
                                try check(sqlite3_bind_double(updateIndexStmt, 2, timestamp))
                                try check(sqlite3_bind_text(updateIndexStmt, 3, row.text, -1, Self.transient))
                                try check(sqlite3_bind_int64(updateIndexStmt, 4, existingDocID))
                                try check(sqlite3_step(updateIndexStmt), expected: SQLITE_DONE)
                                docID = existingDocID

                                if let deleteFTSStmt {
                                    sqlite3_reset(deleteFTSStmt)
                                    sqlite3_clear_bindings(deleteFTSStmt)
                                    try check(sqlite3_bind_int64(deleteFTSStmt, 1, docID))
                                    try check(sqlite3_step(deleteFTSStmt), expected: SQLITE_DONE)
                                }
                            } else {
                                sqlite3_reset(insertIndexStmt)
                                sqlite3_clear_bindings(insertIndexStmt)
                                try check(sqlite3_bind_text(insertIndexStmt, 1, row.id, -1, Self.transient))
                                try check(sqlite3_bind_text(insertIndexStmt, 2, row.session, -1, Self.transient))
                                try check(sqlite3_bind_double(insertIndexStmt, 3, timestamp))
                                try check(sqlite3_bind_text(insertIndexStmt, 4, row.text, -1, Self.transient))
                                try check(sqlite3_step(insertIndexStmt), expected: SQLITE_DONE)
                                docID = sqlite3_last_insert_rowid(db)
                            }

                            if let insertFTSStmt {
                                let segmented = Self.segmentForFTS(row.text)
                                if !segmented.isEmpty {
                                    sqlite3_reset(insertFTSStmt)
                                    sqlite3_clear_bindings(insertFTSStmt)
                                    try check(sqlite3_bind_int64(insertFTSStmt, 1, docID))
                                    try check(sqlite3_bind_text(insertFTSStmt, 2, row.id, -1, Self.transient))
                                    try check(sqlite3_bind_text(insertFTSStmt, 3, row.session, -1, Self.transient))
                                    try check(sqlite3_bind_double(insertFTSStmt, 4, timestamp))
                                    try check(sqlite3_bind_text(insertFTSStmt, 5, segmented, -1, Self.transient))
                                    try check(sqlite3_step(insertFTSStmt), expected: SQLITE_DONE)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    public func searchTranscripts(query: String, limit: Int = 80) throws -> [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }

        if hasFTS5 {
            let matchExpr = Self.buildFTSQuery(trimmed)
            if !matchExpr.isEmpty {
                let sql = """
                    SELECT id FROM transcript_fts
                    WHERE transcript_fts MATCH ?
                    ORDER BY bm25(transcript_fts), date_ts DESC
                    LIMIT ?
                    """
                return try statement(sql) { statement in
                    try check(sqlite3_bind_text(statement, 1, matchExpr, -1, Self.transient))
                    try check(sqlite3_bind_int(statement, 2, Int32(min(limit, Int(Int32.max)))))
                    var ids: [String] = []
                    var status = sqlite3_step(statement)
                    while status == SQLITE_ROW {
                        if let text = sqlite3_column_text(statement, 0) {
                            ids.append(String(cString: text))
                        }
                        status = sqlite3_step(statement)
                    }
                    try check(status, expected: SQLITE_DONE)
                    return ids
                }
            }
        }

        let terms = trimmed.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        guard !terms.isEmpty else { return [] }
        let conditions = terms.map { _ in "text LIKE ? ESCAPE '\\'" }.joined(separator: " AND ")
        let sql = "SELECT id FROM transcript_index WHERE \(conditions) ORDER BY date_ts DESC LIMIT ?"
        return try statement(sql) { statement in
            for (index, term) in terms.enumerated() {
                let escaped = term
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%")
                    .replacingOccurrences(of: "_", with: "\\_")
                try check(sqlite3_bind_text(statement, Int32(index + 1), "%\(escaped)%", -1, Self.transient))
            }
            try check(sqlite3_bind_int(statement, Int32(terms.count + 1), Int32(min(limit, Int(Int32.max)))))
            var ids: [String] = []
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                if let text = sqlite3_column_text(statement, 0) {
                    ids.append(String(cString: text))
                }
                status = sqlite3_step(statement)
            }
            try check(status, expected: SQLITE_DONE)
            return ids
        }
    }

    func lookup(device: UUID, item: UInt64) throws -> Recording? {
        try query("""
            SELECT device,item,begin,received,ack,marked FROM recording WHERE device=? AND item=?
            """, [device.uuidString, String(item)]).first
    }

    func hasAudio(_ url: URL, length: UInt32) -> Bool {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        return size == Int(length)
    }

    func ensureSpace(for bytes: UInt32) throws {
        do {
            let attrs = try files.attributesOfFileSystem(forPath: root.path)
            guard let free = attrs[.systemFreeSize] as? NSNumber else {
                throw StoreError.failure("无法读取可用存储空间")
            }
            guard free.int64Value >= reserve + Int64(bytes) else { throw StoreError.full }
        } catch {
            throw storageError(error)
        }
    }

    func incoming() throws -> IncomingAudio {
        let url = staging.appendingPathComponent(UUID().uuidString + ".partial")
        let attributes: [FileAttributeKey: Any]
        #if os(iOS)
        attributes = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        attributes = [:]
        #endif
        do {
            guard files.createFile(atPath: url.path, contents: nil, attributes: attributes) else {
                try ensureSpace(for: 0)
                throw StoreError.failure("无法建立临时音频文件")
            }
            return try IncomingAudio(url: url)
        } catch {
            try? files.removeItem(at: url)
            throw storageError(error)
        }
    }

    func persist(_ begin: Begin, device: UUID, incoming: IncomingAudio?) throws {
        if let incoming {
            do {
                try incoming.sync()
                let target = audioURL(device, begin.item)
                try Self.prepareDirectory(target.deletingLastPathComponent())
                try Self.syncDirectory(audio)
                if rename(incoming.url.path, target.path) != 0 { throw Self.posixError() }
                try Self.syncDirectory(target.deletingLastPathComponent())
            } catch {
                throw storageError(error)
            }
        }

        let encoded = try JSONEncoder().encode(begin)
        let sql = """
            INSERT INTO recording(device,item,begin,received) VALUES(?,?,?,?)
            ON CONFLICT(device,item) DO UPDATE SET ack=0
            """
        try statement(sql) { statement in
            try bind([device.uuidString, String(begin.item)], to: statement)
            try encoded.withUnsafeBytes {
                try check(sqlite3_bind_blob(statement, 3, $0.baseAddress, Int32($0.count), Self.transient))
            }
            try check(sqlite3_bind_double(statement, 4, Date().timeIntervalSince1970))
            try check(sqlite3_step(statement), expected: SQLITE_DONE)
        }
    }

    private func audioURL(_ device: UUID, _ item: UInt64) -> URL {
        audio.appendingPathComponent(device.uuidString, isDirectory: true).appendingPathComponent("\(item).ogg")
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            _ = try? execute("ROLLBACK")
            throw error
        }
    }

    private func query(_ sql: String, _ bindings: [String]) throws -> [Recording] {
        try statement(sql) { statement in
            try bind(bindings, to: statement)
            var output: [Recording] = []
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                guard let device = UUID(uuidString: String(cString: sqlite3_column_text(statement, 0))),
                      let blob = sqlite3_column_blob(statement, 2) else {
                    throw StoreError.failure("录音数据库记录无效")
                }
                let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 2)))
                let begin = try JSONDecoder().decode(Begin.self, from: data)
                output.append(Recording(device: device, begin: begin,
                                        received: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)),
                                        acknowledged: sqlite3_column_int(statement, 4) != 0,
                                        audio: begin.kind == .audio ? audioURL(device, begin.item) : nil,
                                        marked: sqlite3_column_int(statement, 5) != 0))
                status = sqlite3_step(statement)
            }
            try check(status, expected: SQLITE_DONE)
            return output
        }
    }

    private func run(_ sql: String, _ strings: [String]) throws {
        try statement(sql) {
            try bind(strings, to: $0)
            try check(sqlite3_step($0), expected: SQLITE_DONE)
        }
    }

    private func execute(_ sql: String) throws {
        try Self.exec(db, sql)
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code != SQLITE_OK else { return }
        if code == SQLITE_FULL { throw StoreError.full }
        throw StoreError.failure("录音数据库（\(code)）：\(String(cString: sqlite3_errmsg(db)))")
    }

    private func statement<T>(_ sql: String, body: (OpaquePointer) throws -> T) throws -> T {
        var pointer: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &pointer, nil))
        guard let pointer else { throw StoreError.failure("无法编译录音数据库查询") }
        defer { sqlite3_finalize(pointer) }
        return try body(pointer)
    }

    private func bind(_ strings: [String], to statement: OpaquePointer) throws {
        for (i, value) in strings.enumerated() {
            try check(sqlite3_bind_text(statement, Int32(i + 1), value, -1, Self.transient))
        }
    }

    private func check(_ code: Int32, expected: Int32 = SQLITE_OK) throws {
        guard code != expected else { return }
        if code == SQLITE_FULL { throw StoreError.full }
        throw StoreError.failure("录音数据库（\(code)）：\(String(cString: sqlite3_errmsg(db)))")
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x309F, 0x30A0...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }

    private static func segmentForFTS(_ text: String) -> String {
        var out = String()
        out.reserveCapacity(text.count * 2)
        var previousWasSpace = true
        for scalar in text.unicodeScalars {
            if isCJK(scalar) {
                if !previousWasSpace { out.append(" ") }
                out.unicodeScalars.append(scalar)
                out.append(" ")
                previousWasSpace = true
            } else {
                out.unicodeScalars.append(scalar)
                previousWasSpace = CharacterSet.whitespacesAndNewlines.contains(scalar)
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func buildFTSQuery(_ query: String) -> String {
        let rawTerms = query.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        var clauses: [String] = []
        for raw in rawTerms {
            var tokens: [(text: String, isCJK: Bool)] = []
            var buffer = ""
            func flushBuffer() {
                if !buffer.isEmpty {
                    tokens.append((buffer, false))
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            for scalar in raw.unicodeScalars {
                if isCJK(scalar) {
                    flushBuffer()
                    tokens.append((String(scalar), true))
                } else if CharacterSet.alphanumerics.contains(scalar) {
                    buffer.unicodeScalars.append(scalar)
                } else {
                    flushBuffer()
                }
            }
            flushBuffer()
            guard !tokens.isEmpty else { continue }
            let phrase = tokens.map { $0.text.replacingOccurrences(of: "\"", with: "\"\"") }.joined(separator: " ")
            let suffix = (tokens.last?.isCJK == false) ? "*" : ""
            clauses.append("\"\(phrase)\"\(suffix)")
        }
        return clauses.joined(separator: " ")
    }

    private static func prepareDirectory(_ url: URL) throws {
        var attributes: [FileAttributeKey: Any] = [:]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: attributes)
        #if os(iOS)
        try FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)
        #endif
    }

    private static func syncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        if fsync(fd) != 0 { throw posixError() }
    }

    fileprivate static func posixError() -> Error {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

final class IncomingAudio {
    let url: URL
    let handle: FileHandle

    init(url: URL) throws {
        self.url = url
        handle = try FileHandle(forWritingTo: url)
    }

    deinit {
        try? handle.close()
        try? FileManager.default.removeItem(at: url)
    }

    func sync() throws {
        let fd = handle.fileDescriptor
        if fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 { throw RecordingStore.posixError() }
        try handle.close()
    }
}

func storageError(_ error: Error) -> Error {
    let error = error as NSError
    if (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOSPC)) ||
        (error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError) {
        return StoreError.full
    }
    if let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError { return storageError(cause) }
    return error
}
