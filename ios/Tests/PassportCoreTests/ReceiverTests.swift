import Foundation
import SQLite3
@testable import PassportCore
import XCTest

final class ReceiverTests: XCTestCase {
    private struct Record: Decodable {
        let kind: String
        let hex: String
        var bytes: Data {
            Data(stride(from: 0, to: hex.count, by: 2).map { index in
                let start = hex.index(hex.startIndex, offsetBy: index)
                let end = hex.index(start, offsetBy: 2)
                return UInt8(hex[start..<end], radix: 16)!
            })
        }
    }

    private struct Capture: Decodable { let sequence: [Record] }

    private let device = UUID(uuidString: "C89B5BC5-B544-4591-8E18-2C36BDCE0CDB")!
    private var root: URL!
    private var fixtureRoot: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url.deleteLastPathComponent() }
        return url.appendingPathComponent("shared/tests")
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func testSharedMTU64() throws { try verifyTransfer(64) }
    func testSharedMTU247() throws { try verifyTransfer(247) }

    func testNegativeCRCOffsetAndInvalidEvent() throws {
        let negatives = try load([String: Capture].self, "negatives")
        let store = try RecordingStore(root: root)
        for name in ["crc_mismatch", "offset_gap", "empty_event_nonzero_crc"] {
            let receiver = Receiver(store: store, device: device)
            let capture = try XCTUnwrap(negatives[name])
            let actions = feed(capture.sequence, to: receiver)
            XCTAssertFalse(actions.contains { if case .send(.ack) = $0 { return true }; return false }, name)
            if name == "empty_event_nonzero_crc" {
                XCTAssertTrue(actions.contains { if case .pause = $0 { return true }; return false })
            } else {
                XCTAssertTrue(actions.contains(.send(.retry(101))), name)
            }
        }
        XCTAssertTrue(try store.recordings().isEmpty)
        XCTAssertTrue(try store.pendingACKs(device: device).isEmpty)
    }

    func testTruncatedAndRecoveryFromCleanBegin() throws {
        let negative = try XCTUnwrap(load([String: Capture].self, "negatives")["truncated_data"])
        let store = try RecordingStore(root: root)
        var receiver: Receiver? = Receiver(store: store, device: device)
        XCTAssertTrue(feed(negative.sequence, to: receiver!).isEmpty)
        XCTAssertEqual(receiver?.inFlight, 101)
        receiver = nil
        XCTAssertTrue(try store.recordings().isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Incoming").path).isEmpty)
        let fresh = Receiver(store: store, device: device)
        XCTAssertTrue(feed(try audio101(), to: fresh).contains(.send(.ack(101))))
        XCTAssertEqual(try store.recordings().count, 1)
    }

    func testDuplicateACKAndConflictAfterRestart() throws {
        let good = try audio101()
        do {
            let store = try RecordingStore(root: root)
            let receiver = Receiver(store: store, device: device)
            XCTAssertTrue(feed(good, to: receiver).contains(.send(.ack(101))))
        }

        let store = try RecordingStore(root: root)
        XCTAssertEqual(try store.pendingACKs(device: device), [101])
        let receiver = Receiver(store: store, device: device)
        let begin = try XCTUnwrap(good.first)
        XCTAssertEqual(receiver.receive(begin.bytes), [.duplicate(101), .send(.ack(101))])
        XCTAssertTrue(feed(Array(good.dropFirst()), to: receiver).isEmpty)
        try store.confirmACK(device: device, item: 101)
        try store.confirmACK(device: device, item: 101)
        XCTAssertTrue(try store.pendingACKs(device: device).isEmpty)
        XCTAssertEqual(receiver.receive(begin.bytes), [.duplicate(101), .send(.ack(101))])
        let bad = try XCTUnwrap(load([String: Capture].self, "negatives")["item_id_conflict"])
        let conflict = feed(bad.sequence, to: receiver)
        XCTAssertTrue(conflict.contains { if case .pause = $0 { return true }; return false })
        XCTAssertFalse(conflict.contains(.send(.ack(101))))
        let row = try XCTUnwrap(store.recordings().first)
        XCTAssertEqual(try store.recordings().count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(row.audio)), try Data(contentsOf: fixtureRoot.appendingPathComponent("audio/seg-0.ogg")))
    }

    func testNoACKOrRetryOnStoragePressure() throws {
        let store = try RecordingStore(root: root, reserve: Int64.max / 2)
        let receiver = Receiver(store: store, device: device)
        let actions = feed(try audio101(), to: receiver)
        XCTAssertEqual(actions.count, 1)
        guard case let .pause(message) = actions.first else { return XCTFail("Expected storage pause") }
        XCTAssertTrue(message.contains("存储空间不足"))
        XCTAssertTrue(try store.recordings().isEmpty)
    }

    func testCommitFailureLeavesItemUnacknowledgedAndRetryable() throws {
        let store = try RecordingStore(root: root)
        let receiver = Receiver(store: store, device: device)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("Recordings.sqlite").path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(sqlite3_exec(handle, """
            CREATE TRIGGER reject_item BEFORE INSERT ON recording
            BEGIN SELECT RAISE(ABORT, 'fixture rejects insert'); END
            """, nil, nil, nil), SQLITE_OK)

        let frames = try audio101()
        let failed = feed(frames, to: receiver)
        XCTAssertTrue(failed.contains { if case .pause = $0 { return true }; return false })
        XCTAssertFalse(failed.contains(.send(.ack(101))))
        XCTAssertTrue(try store.recordings().isEmpty)
        XCTAssertTrue(try store.pendingACKs(device: device).isEmpty)

        XCTAssertEqual(sqlite3_exec(handle, "DROP TRIGGER reject_item", nil, nil, nil), SQLITE_OK)
        let again = Receiver(store: store, device: device)
        XCTAssertTrue(feed(frames, to: again).contains(.send(.ack(101))))
        XCTAssertEqual(try store.pendingACKs(device: device), [101])
    }

    func testRetryBudgetAndInternalOggCRC() throws {
        let store = try RecordingStore(root: root)
        let receiver = Receiver(store: store, device: device)
        let capture = try XCTUnwrap(load([String: Capture].self, "negatives")["crc_mismatch"])
        for _ in 0..<2 {
            XCTAssertTrue(feed(capture.sequence, to: receiver).contains(.send(.retry(101))))
        }
        XCTAssertTrue(feed(capture.sequence, to: receiver).contains { if case .pause = $0 { return true }; return false })
        var badOgg = try Data(contentsOf: fixtureRoot.appendingPathComponent("audio/seg-0.ogg"))
        badOgg[29] ^= 1
        XCTAssertThrowsError(try OggAudio.decode(badOgg, samples: 64_000))
        XCTAssertTrue(try store.recordings().isEmpty)
    }

    func testTimelineDistinguishesMissingFromKnownGap() throws {
        let store = try RecordingStore(root: root)
        let receiver = Receiver(store: store, device: device)
        let capture = try load(Capture.self, "transfer-mtu247")
        var item = UInt64(0)
        for record in capture.sequence where record.kind != "PHONE_ACK_AFTER_PERSIST" {
            if case let .begin(begin) = try Notice.parse(record.bytes) { item = begin.item }
            if item != 102 { _ = receiver.receive(record.bytes) }
        }
        let session = try XCTUnwrap(RecordingSession.build(store.recordings()).first)
        XCTAssertEqual(session.entries.filter { $0.recording == nil }.map(\.duration), [4])
        XCTAssertEqual(session.entries.filter { $0.recording?.begin.kind == .knownGap }.map(\.duration), [0.5])
        XCTAssertTrue(session.ended)
    }

    private func verifyTransfer(_ mtu: Int) throws {
        let capture = try load(Capture.self, "transfer-mtu\(mtu)")
        let store = try RecordingStore(root: root)
        let receiver = Receiver(store: store, device: device)
        var ack: Data?
        var sessionAudio = 0
        for record in capture.sequence {
            if record.kind == "PHONE_ACK_AFTER_PERSIST" {
                XCTAssertEqual(ack, record.bytes)
                ack = nil
                let item: UInt64 = record.bytes.le(1)
                XCTAssertTrue(try store.pendingACKs(device: device).contains(item))
                try store.confirmACK(device: device, item: item)
                continue
            }
            XCTAssertLessThanOrEqual(record.bytes.count, mtu - 3)
            XCTAssertNil(ack)
            for action in receiver.receive(record.bytes) {
                switch action {
                case let .send(.ack(item)): ack = Control.ack(item).bytes
                case let .fault(message), let .pause(message): XCTFail(message)
                default: break
                }
            }
        }

        let rows = try store.recordings()
        XCTAssertEqual(rows.count, 7)
        XCTAssertTrue(rows.allSatisfy(\.acknowledged))
        for (index, row) in rows.filter({ $0.audio != nil }).sorted(by: { $0.begin.item < $1.begin.item }).enumerated() {
            let url = try XCTUnwrap(row.audio)
            XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: fixtureRoot.appendingPathComponent("audio/seg-\(index).ogg")))
            let pcm = try OggAudio.decode(url, samples: row.begin.samples)
            XCTAssertTrue(pcm.contains { abs(Int($0)) > 500 })
            sessionAudio += pcm.count
        }
        XCTAssertEqual(sessionAudio, 176_644)
    }

    private func audio101() throws -> [Record] {
        let capture = try load(Capture.self, "transfer-mtu64")
        return try capture.sequence.filter { record in
            guard record.kind != "PHONE_ACK_AFTER_PERSIST" else { return false }
            switch try Notice.parse(record.bytes) {
            case let .begin(begin): return begin.item == 101
            case let .fragment(item, _, _), let .end(item): return item == 101
            case .status: return false
            }
        }
    }

    private func feed(_ records: [Record], to receiver: Receiver) -> [ReceiveAction] {
        records.filter { $0.kind != "PHONE_ACK_AFTER_PERSIST" }.flatMap { receiver.receive($0.bytes) }
    }

    private func load<T: Decodable>(_ type: T.Type, _ file: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: fixtureRoot.appendingPathComponent(file + ".json")))
    }
}
