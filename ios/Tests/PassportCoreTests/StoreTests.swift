import Foundation
import SQLite3
@testable import PassportCore
import XCTest

final class StoreTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    private func makeAudioBegin(item: UInt64, session: UInt64, utcDate: Date, offset: UInt64 = 0,
                                samples: UInt32 = 16_000, ogg: Data) -> Begin {
        Begin(
            item: item,
            session: session,
            kind: .audio,
            utc: UInt64(utcDate.timeIntervalSince1970 * 1_000),
            offset: offset,
            samples: samples,
            length: UInt32(ogg.count),
            crc: CRC32.compute(ogg)
        )
    }

    private func sampleOgg(samples: Int = 8_000, serial: UInt32 = 1) throws -> Data {
        let pcm: [Int16] = (0..<samples).map { i in
            Int16(clamping: Int((sin(Double(i) * 0.15) * 8_000).rounded()))
        }
        return try OggAudio.encode(pcm, serial: serial)
    }

    func testRootDirectoryIsExcludedFromBackup() throws {
        _ = try RecordingStore(root: root)
        let values = try root.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testBackwardCompatibleOpenOfLegacySQLiteDatabase() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dbPath = root.appendingPathComponent("Recordings.sqlite").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE recording (
                device TEXT NOT NULL, item TEXT NOT NULL, begin BLOB NOT NULL,
                received REAL NOT NULL, ack INTEGER NOT NULL DEFAULT 0, marked INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (device, item)
            );
            CREATE INDEX pending_ack ON recording(device, ack, received);
            """, nil, nil, nil), SQLITE_OK)

        let device = UUID()
        let begin = Begin(item: 1, session: 1, kind: .start, utc: 1_700_000_000_000,
                          offset: 0, samples: 0, length: 0, crc: 0)
        let encoded = try JSONEncoder().encode(begin)
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO recording(device,item,begin,received,ack) VALUES(?,?,?,?,1)", -1, &stmt, nil), SQLITE_OK)
        sqlite3_bind_text(stmt, 1, device.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, "1", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        _ = encoded.withUnsafeBytes {
            sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        sqlite3_bind_double(stmt, 4, 1_700_000_000)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        sqlite3_finalize(stmt)
        sqlite3_close(db)

        let store = try RecordingStore(root: root)
        let rows = try store.recordings()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].begin, begin)
        XCTAssertEqual(try store.nextLocalIDs(device: device).item, 2)
        XCTAssertEqual(try store.nextLocalIDs(device: device).session, 2)
    }

    func testInsertLocalNextLocalIDsAndStorageSummary() throws {
        let store = try RecordingStore(root: root)
        let phone = UUID()
        let demo = UUID()

        let emptyIDs = try store.nextLocalIDs(device: phone)
        XCTAssertEqual(emptyIDs.item, 1)
        XCTAssertEqual(emptyIDs.session, 1)

        let now = Date()
        let ogg1 = try sampleOgg(samples: 8_000, serial: 10)
        let ogg2 = try sampleOgg(samples: 8_000, serial: 11)
        let demoOgg = try sampleOgg(samples: 8_000, serial: 12)

        let start = Begin(item: 1, session: 1, kind: .start, utc: UInt64(now.timeIntervalSince1970 * 1_000),
                          offset: 0, samples: 0, length: 0, crc: 0)
        let seg1 = makeAudioBegin(item: 2, session: 1, utcDate: now, offset: 0, samples: 8_000, ogg: ogg1)
        let seg2 = makeAudioBegin(item: 5, session: 2, utcDate: now, offset: 0, samples: 8_000, ogg: ogg2)
        let demoSeg = makeAudioBegin(item: 1, session: 1, utcDate: now, offset: 0, samples: 8_000, ogg: demoOgg)

        try store.insertLocal(start, device: phone, audioData: nil)
        try store.insertLocal(seg1, device: phone, audioData: ogg1)
        try store.insertLocal(seg2, device: phone, audioData: ogg2)
        try store.insertLocal(demoSeg, device: demo, audioData: demoOgg)

        // Locally inserted rows have ack == 1, so pendingACKs must be empty.
        XCTAssertTrue(try store.pendingACKs(device: phone).isEmpty)
        XCTAssertTrue(try store.pendingACKs(device: demo).isEmpty)

        let nextPhone = try store.nextLocalIDs(device: phone)
        XCTAssertEqual(nextPhone.item, 6)
        XCTAssertEqual(nextPhone.session, 3)

        let nextDemo = try store.nextLocalIDs(device: demo)
        XCTAssertEqual(nextDemo.item, 2)
        XCTAssertEqual(nextDemo.session, 2)

        // Verify audio file on disk decodes cleanly
        let phoneRec = try XCTUnwrap(store.recordings().first { $0.device == phone && $0.begin.item == 2 })
        let decoded = try OggAudio.decode(XCTUnwrap(phoneRec.audio), samples: 8_000)
        XCTAssertEqual(decoded.count, 8_000)

        let summary = try store.storageSummary(demoDevice: demo)
        XCTAssertEqual(summary.audioBytes, Int64(ogg1.count + ogg2.count + demoOgg.count))
        XCTAssertEqual(summary.audioSegments, 3)
        XCTAssertEqual(summary.sessionCount, 3) // phone/1, phone/2, demo/1
        XCTAssertEqual(summary.demoSegments, 1)
    }

    func testDeleteSessionAndDeleteDeviceRemoveRowsFilesAndTranscripts() throws {
        let store = try RecordingStore(root: root)
        let phone = UUID()
        let demo = UUID()
        let now = Date()

        let ogg1 = try sampleOgg(samples: 8_000, serial: 20)
        let ogg2 = try sampleOgg(samples: 8_000, serial: 21)
        let demoOgg = try sampleOgg(samples: 8_000, serial: 22)

        try store.insertLocal(makeAudioBegin(item: 1, session: 1, utcDate: now, samples: 8_000, ogg: ogg1),
                              device: phone, audioData: ogg1)
        try store.insertLocal(makeAudioBegin(item: 2, session: 2, utcDate: now, samples: 8_000, ogg: ogg2),
                              device: phone, audioData: ogg2)
        try store.insertLocal(makeAudioBegin(item: 1, session: 1, utcDate: now, samples: 8_000, ogg: demoOgg),
                              device: demo, audioData: demoOgg)

        let s1URL = try XCTUnwrap(store.recordings().first { $0.device == phone && $0.begin.session == 1 }?.audio)
        let s2URL = try XCTUnwrap(store.recordings().first { $0.device == phone && $0.begin.session == 2 }?.audio)
        let demoFolder = root.appendingPathComponent("Audio/\(demo.uuidString)", isDirectory: true)

        try store.indexTranscripts([
            (id: "t1", session: "\(phone.uuidString)/1", date: now, text: "第一段咖啡讨论"),
            (id: "t2", session: "\(phone.uuidString)/2", date: now, text: "第二段咖啡讨论"),
            (id: "t3", session: "\(demo.uuidString)/1", date: now, text: "示例咖啡讨论")
        ])
        XCTAssertEqual(Set(try store.searchTranscripts(query: "咖啡")), Set(["t1", "t2", "t3"]))

        // Delete session 1 on phone
        try store.deleteSession(device: phone, session: 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: s1URL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: s2URL.path))
        XCTAssertEqual(Set(try store.searchTranscripts(query: "咖啡")), Set(["t2", "t3"]))

        let afterSessionDelete = try store.storageSummary(demoDevice: demo)
        XCTAssertEqual(afterSessionDelete.audioSegments, 2)
        XCTAssertEqual(afterSessionDelete.sessionCount, 2)
        XCTAssertEqual(afterSessionDelete.demoSegments, 1)

        // Delete demo device entirely
        try store.deleteDevice(device: demo)
        XCTAssertFalse(FileManager.default.fileExists(atPath: demoFolder.path))
        XCTAssertEqual(try store.searchTranscripts(query: "咖啡"), ["t2"])

        let afterDeviceDelete = try store.storageSummary(demoDevice: demo)
        XCTAssertEqual(afterDeviceDelete.audioSegments, 1)
        XCTAssertEqual(afterDeviceDelete.sessionCount, 1)
        XCTAssertEqual(afterDeviceDelete.demoSegments, 0)
        XCTAssertEqual(afterDeviceDelete.audioBytes, Int64(ogg2.count))
    }

    func testDeleteAudioOlderThanKeepsMetadataAndRemovesOldOggFiles() throws {
        let store = try RecordingStore(root: root)
        let phone = UUID()
        let oldDate = Date().addingTimeInterval(-45 * 86_400)
        let recentDate = Date().addingTimeInterval(-2 * 86_400)

        let oldOgg = try sampleOgg(samples: 8_000, serial: 30)
        let recentOgg = try sampleOgg(samples: 8_000, serial: 31)

        try store.insertLocal(makeAudioBegin(item: 1, session: 1, utcDate: oldDate, samples: 8_000, ogg: oldOgg),
                              device: phone, audioData: oldOgg)
        try store.insertLocal(makeAudioBegin(item: 2, session: 2, utcDate: recentDate, samples: 8_000, ogg: recentOgg),
                              device: phone, audioData: recentOgg)

        let oldURL = try XCTUnwrap(store.recordings().first { $0.begin.item == 1 }?.audio)
        let recentURL = try XCTUnwrap(store.recordings().first { $0.begin.item == 2 }?.audio)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentURL.path))

        let removedCount = try store.deleteAudioOlderThan(days: 30)
        XCTAssertEqual(removedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentURL.path))

        // Metadata rows stay intact!
        XCTAssertEqual(try store.recordings().count, 2)
        let summary = try store.storageSummary()
        XCTAssertEqual(summary.audioSegments, 1)
        XCTAssertEqual(summary.audioBytes, Int64(recentOgg.count))
        XCTAssertEqual(summary.sessionCount, 2)

        // Running again removes 0 files
        XCTAssertEqual(try store.deleteAudioOlderThan(days: 30), 0)
    }

    func testFTS5IndexingUpdatingAndCJKPlusEnglishSearch() throws {
        let store = try RecordingStore(root: root)
        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_300)

        try store.indexTranscripts([
            (id: "p1", session: "dev/1", date: t1, text: "今天下午三点去买馄饨和咖啡，顺便找 Alice 聊 PassportCore"),
            (id: "p2", session: "dev/1", date: t2, text: "炖馄配清汤，第3天安排评审"),
            (id: "p3", session: "dev/2", date: t3, text: "C++ 和 Swift 编译器优化讨论，NOT OR (测试)")
        ])

        // Chinese phrase search: exact adjacent match, does NOT falsely match reversed chars "炖馄"
        XCTAssertEqual(try store.searchTranscripts(query: "馄饨"), ["p1"])
        // Single CJK character search matches both p1 and p2
        XCTAssertEqual(Set(try store.searchTranscripts(query: "馄")), Set(["p1", "p2"]))
        // Mixed CJK + digit phrase
        XCTAssertEqual(try store.searchTranscripts(query: "第3天"), ["p2"])
        // English case-insensitive prefix search
        XCTAssertEqual(try store.searchTranscripts(query: "passport"), ["p1"])
        // Multi-term CJK + English AND search
        XCTAssertEqual(try store.searchTranscripts(query: "馄饨 alice"), ["p1"])
        // FTS5 reserved words and punctuation do not crash
        XCTAssertEqual(try store.searchTranscripts(query: "NOT OR (测试)"), ["p3"])
        XCTAssertEqual(try store.searchTranscripts(query: "C++"), ["p3"])
        XCTAssertEqual(try store.searchTranscripts(query: "   "), [])

        // Updating an existing paragraph ID replaces old content without duplicates
        try store.indexTranscripts([
            (id: "p1", session: "dev/1", date: t3, text: "改去吃拉面了，和 Bob 聊 Swift")
        ])
        XCTAssertEqual(try store.searchTranscripts(query: "馄饨"), [])
        XCTAssertEqual(try store.searchTranscripts(query: "拉面"), ["p1"])
        XCTAssertEqual(try store.searchTranscripts(query: "Swift", limit: 1).count, 1)
        XCTAssertEqual(Set(try store.searchTranscripts(query: "Swift", limit: 10)), Set(["p1", "p3"]))
    }
}
