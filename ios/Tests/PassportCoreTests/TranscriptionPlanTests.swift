import XCTest
@testable import PassportCore

final class TranscriptionPlanTests: XCTestCase {
    private func audio(_ count: Int) -> [TranscriptionPlan.Piece] {
        (0..<count).map { .init(item: UInt64($0), crc: UInt32($0 * 7), samples: 64_000) }
    }

    func testActiveRecordingBecomesReadyAtFifteenMinutesAndStaysReadyAcrossCheckpoints() {
        var pieces = audio(224)
        XCTAssertNil(TranscriptionPlan.next(pieces, saved: nil, flushTail: false))
        pieces = audio(225)

        var saved: String?
        var cursor = 0
        while let next = TranscriptionPlan.next(pieces, saved: saved, flushTail: false) {
            XCTAssertEqual(next.lowerBound, cursor)
            XCTAssertLessThanOrEqual(next.count, 12)
            cursor = next.upperBound
            saved = pieces.prefix(cursor).map(\.key).joined(separator: ",")
        }
        XCTAssertEqual(cursor, 225)
        pieces = audio(226)
        XCTAssertNil(TranscriptionPlan.next(pieces, saved: saved, flushTail: false))
        XCTAssertEqual(TranscriptionPlan.next(pieces, saved: saved, flushTail: true), 225..<226)
        XCTAssertEqual(TranscriptionPlan.next(audio(450), saved: saved, flushTail: false), 225..<237)
    }

    func testEarlierAudioBackfillRestartsAtFirstChangedPiece() {
        let original = audio(6)
        let saved = [original[0], original[1], original[3], original[4], original[5]].map(\.key).joined(separator: ",")
        XCTAssertEqual(TranscriptionPlan.next(original, saved: saved, flushTail: true), 2..<6)
        XCTAssertNil(TranscriptionPlan.next(Array(original.prefix(2)), saved: saved, flushTail: true))
    }

    func testSavedLegacyFingerprintsKeepAlreadyTranscribedSessions() {
        let pieces = audio(3)
        XCTAssertNil(TranscriptionPlan.next(pieces, saved: "0:0,1:7,2:14", flushTail: true))
        XCTAssertEqual(TranscriptionPlan.next(pieces, saved: "0:0,1:7", flushTail: true), 2..<3)
        XCTAssertNil(TranscriptionPlan.next([], saved: nil, flushTail: true))
    }
}
