import Foundation
@testable import PassportCore
import XCTest

final class OggAudioTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    private func sineWave(samples: Int, frequency: Double = 440, amplitude: Double = 10_000) -> [Int16] {
        (0..<samples).map { index in
            let phase = 2 * Double.pi * frequency * Double(index) / Double(OggAudio.sampleRate)
            return Int16(clamping: Int((sin(phase) * amplitude).rounded()))
        }
    }

    func testEncodeDecodeRoundTripExactAndNonSilent() throws {
        let pcm = sineWave(samples: 16_000)
        let encoded = try OggAudio.encode(pcm, serial: 42)
        XCTAssertTrue(encoded.starts(with: Data("OggS".utf8)))
        XCTAssertTrue(encoded.range(of: Data("OpusHead".utf8)) != nil)
        XCTAssertTrue(encoded.range(of: Data("声记 iPhone".utf8)) != nil)

        let url = root.appendingPathComponent("roundtrip.ogg")
        try encoded.write(to: url)

        let decoded = try OggAudio.decode(url, samples: UInt32(pcm.count))
        XCTAssertEqual(decoded.count, pcm.count)

        let peak = decoded.map { abs(Int($0)) }.max() ?? 0
        XCTAssertGreaterThan(peak, 3_000, "Decoded waveform should preserve strong signal energy")

        let rms = sqrt(decoded.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(decoded.count))
        XCTAssertGreaterThan(rms, 2_000, "Decoded RMS should be non-silent")
    }

    func testEncodeDecodePartialAndMultiPageBoundaries() throws {
        // Covers: sub-frame (100), non-multiple (500, 16_123), exact 50-packet boundary (15_896),
        // and multi-page 4-second segment (64_000).
        for sampleCount in [100, 500, 15_896, 16_123, 64_000] {
            let pcm = sineWave(samples: sampleCount, frequency: 520, amplitude: 9_000)
            let ogg = try OggAudio.encode(pcm, serial: UInt32(sampleCount), bitrate: 24_000)
            let url = root.appendingPathComponent("seg-\(sampleCount).ogg")
            try ogg.write(to: url)

            let decoded = try OggAudio.decode(url, samples: UInt32(sampleCount))
            XCTAssertEqual(decoded.count, sampleCount, "Sample count mismatch for \(sampleCount)")
            if sampleCount >= 500 {
                XCTAssertTrue(decoded.contains { abs(Int($0)) > 2_000 }, "Expected non-silent audio for \(sampleCount)")
            }
        }
    }

    func testEncodeRejectsInvalidInputs() {
        XCTAssertThrowsError(try OggAudio.encode([], serial: 1))
        XCTAssertThrowsError(try OggAudio.encode([Int16](repeating: 0, count: 120 * 16_000 + 1), serial: 1))
        XCTAssertThrowsError(try OggAudio.encode([Int16](repeating: 0, count: 320), serial: 1, bitrate: 1_000))
    }

    func testZIPArchiveStoresOggWithMethodZeroAndValidCRC() throws {
        let pcm = sineWave(samples: 8_000)
        let oggData = try OggAudio.encode(pcm, serial: 99)
        let oggURL = root.appendingPathComponent("clip.ogg")
        try oggData.write(to: oggURL)

        let zipURL = root.appendingPathComponent("export/clips.zip")
        try ZIPArchive.write([ZIPArchive.Entry(path: "audio/clip.ogg", source: oggURL)], to: zipURL)

        let zip = try Data(contentsOf: zipURL)
        // Local file header signature 0x04034b50
        XCTAssertEqual(zip.le(0) as UInt32, 0x04034b50)
        // Compression method at offset 8 must be 0 (STORE)
        XCTAssertEqual(zip.le(8) as UInt16, 0)
        // CRC32 at offset 14
        XCTAssertEqual(zip.le(14) as UInt32, CRC32.compute(oggData))
        // Compressed == uncompressed == oggData.count
        XCTAssertEqual(zip.le(18) as UInt32, UInt32(oggData.count))
        XCTAssertEqual(zip.le(22) as UInt32, UInt32(oggData.count))

        let nameLen = Int(zip.le(26) as UInt16)
        let extraLen = Int(zip.le(28) as UInt16)
        let dataStart = 30 + nameLen + extraLen
        let storedPayload = zip[dataStart..<(dataStart + oggData.count)]
        XCTAssertEqual(Data(storedPayload), oggData)
    }
}
