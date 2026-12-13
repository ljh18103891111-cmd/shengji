import CPassportOpus
import Foundation

public enum OggAudio {
    public static let sampleRate = 16_000
    private static let capture = Data("OggS".utf8)
    private static let head = Data("OpusHead".utf8)
    private static let tags = Data("OpusTags".utf8)

    private static let crcTable: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index) << 24) { value, _ in
            (value << 1) ^ (value & 0x80000000 == 0 ? 0 : 0x04C11DB7)
        }
    }

    public static func decode(_ url: URL, samples: UInt32) throws -> [Int16] {
        try decode(Data(contentsOf: url, options: .mappedIfSafe), samples: samples)
    }

    public static func decode(_ bytes: Data, samples: UInt32) throws -> [Int16] {
        guard bytes.count <= 16 * 1024 * 1024 else { throw invalid("文件大小超限") }
        let data = bytes.startIndex == 0 ? bytes : Data(bytes)
        guard samples > 0, samples <= 120 * 16_000 else { throw invalid("样本数超限") }
        var code: Int32 = 0
        guard let decoder = opus_decoder_create(Int32(sampleRate), 1, &code), code == OPUS_OK else {
            throw invalid("无法创建 Opus 解码器（\(code)）")
        }
        defer { opus_decoder_destroy(decoder) }

        var serial: UInt32?
        var sequence: UInt32 = 0
        var position = 0
        var packet = Data()
        var packetIndex = 0
        var pcm: [Int16] = []
        var buffer = [Int16](repeating: 0, count: 1_920)
        var preSkip = 0
        var gain: Float = 1
        var eos = false
        var lastGranule: UInt64 = 0
        var finalGranule: UInt64 = 0

        while position < data.count {
            guard !eos, data.count - position >= 27, data[position..<position + 4] == capture,
                  data[position + 4] == 0 else { throw invalid("页头或 EOS 无效") }
            let flags = data[position + 5]
            let granule: UInt64 = data.le(position + 6)
            let pageSerial: UInt32 = data.le(position + 14)
            let pageSequence: UInt32 = data.le(position + 18)
            let checksum: UInt32 = data.le(position + 22)
            let laces = Int(data[position + 26])
            let bodyStart = position + 27 + laces
            guard bodyStart <= data.count, flags & 0xF8 == 0,
                  (flags & 1 != 0) == !packet.isEmpty,
                  (flags & 2 != 0) == (sequence == 0),
                  pageSequence == sequence, serial == nil || serial == pageSerial else {
                throw invalid("页序号、流 ID 或续包标志无效")
            }
            serial = pageSerial
            sequence += 1
            let table = data[(position + 27)..<bodyStart]
            let pageEnd = bodyStart + table.reduce(0) { $0 + Int($1) }
            guard pageEnd <= data.count else { throw invalid("页截断") }
            var crc: UInt32 = 0
            for index in position..<pageEnd {
                let byte: UInt8 = (22...25).contains(index - position) ? 0 : data[index]
                crc = (crc << 8) ^ crcTable[Int((crc >> 24) ^ UInt32(byte))]
            }
            guard crc == checksum else { throw invalid("页 CRC 错误") }

            var body = bodyStart
            for lace in table {
                let end = body + Int(lace)
                packet.append(contentsOf: data[body..<end])
                body = end
                if lace == 255 { continue }
                switch packetIndex {
                case 0:
                    guard packet.count == 19, packet.starts(with: head), packet[8] == 1,
                          packet[9] == 1, packet[18] == 0, packet.le(12) as UInt32 == 16_000 else {
                        throw invalid("OpusHead 无效或并非 16 kHz 单声道")
                    }
                    preSkip = Int(packet.le(10) as UInt16)
                    let outputGain = Int16(bitPattern: packet.le(16))
                    gain = pow(10, Float(outputGain) / (20 * 256))
                case 1:
                    guard packet.count >= 16, packet.starts(with: tags) else { throw invalid("OpusTags 无效") }
                    let vendor: UInt32 = packet.le(8)
                    guard Int(vendor) <= packet.count - 16 else { throw invalid("OpusTags 截断") }
                    var commentOffset = 16 + Int(vendor)
                    let comments: UInt32 = packet.le(commentOffset - 4)
                    guard Int(comments) <= (packet.count - commentOffset) / 4 else { throw invalid("OpusTags 截断") }
                    for _ in 0..<comments {
                        guard packet.count - commentOffset >= 4 else { throw invalid("OpusTags 截断") }
                        let length: UInt32 = packet.le(commentOffset)
                        commentOffset += 4
                        guard Int(length) <= packet.count - commentOffset else { throw invalid("OpusTags 截断") }
                        commentOffset += Int(length)
                    }
                default:
                    guard !packet.isEmpty else { throw invalid("Opus 音频包为空") }
                    let decoded = packet.withUnsafeBytes { raw in
                        opus_decode(decoder, raw.bindMemory(to: UInt8.self).baseAddress,
                                    Int32(packet.count), &buffer, Int32(buffer.count), 0)
                    }
                    guard decoded > 0, pcm.count + Int(decoded) <= Int(samples) + preSkip / 3 + 1_920 else {
                        throw invalid("Opus 音频包无效或超过声明时长")
                    }
                    pcm.append(contentsOf: buffer.prefix(Int(decoded)))
                }
                packetIndex += 1
                packet.removeAll(keepingCapacity: true)
            }
            if granule != UInt64.max {
                guard granule >= lastGranule, granule <= UInt64(pcm.count) * 3 else {
                    throw invalid("Ogg granule 超出已解码范围")
                }
                lastGranule = granule
            }
            if flags & 4 != 0 {
                guard packet.isEmpty, granule != UInt64.max else { throw invalid("EOS 不完整") }
                eos = true
                finalGranule = granule
            }
            position = pageEnd
        }

        let skip = preSkip / 3
        guard eos, packetIndex >= 3, finalGranule >= UInt64(preSkip),
              (finalGranule - UInt64(preSkip)) / 3 == UInt64(samples),
              skip + Int(samples) <= pcm.count else { throw invalid("容器时长与卡片声明不一致") }
        let output = pcm[skip..<(skip + Int(samples))]
        if gain == 1 { return Array(output) }
        return output.map { sample in
            Int16(clamping: Int((Float(sample) * gain).rounded()))
        }
    }

    public static func encode(_ samples: [Int16], serial: UInt32, bitrate: Int32 = 24_000) throws -> Data {
        guard !samples.isEmpty, samples.count <= 120 * sampleRate else { throw invalid("样本数超限") }
        guard bitrate >= 6_000, bitrate <= 510_000 else { throw invalid("码率无效") }

        var code: Int32 = 0
        guard let encoder = opus_encoder_create(Int32(sampleRate), 1, OPUS_APPLICATION_VOIP, &code),
              code == OPUS_OK else {
            throw invalid("无法创建 Opus 编码器（\(code)）")
        }
        defer { opus_encoder_destroy(encoder) }

        let frameSize = 320 // 20 ms at 16 kHz (960 samples at 48 kHz)
        let preSkip48k: UInt16 = 312 // 104 samples at 16 kHz = Fs/400 + Fs/250 lookahead for VOIP mode
        let preSkip16k = Int(preSkip48k) / 3
        let totalNeeded = samples.count + preSkip16k
        let frameCount = (totalNeeded + frameSize - 1) / frameSize
        let maxPacketBytes = min(1_275, max(64, Int((Int64(bitrate) * 20) / 4_000)))

        var frame = [Int16](repeating: 0, count: frameSize)
        var encodedBuffer = [UInt8](repeating: 0, count: maxPacketBytes)
        var packets: [Data] = []
        packets.reserveCapacity(frameCount)

        for frameIndex in 0..<frameCount {
            let start = frameIndex * frameSize
            let copyCount = max(0, min(frameSize, samples.count - start))
            if copyCount > 0 {
                for i in 0..<copyCount {
                    frame[i] = samples[start + i]
                }
            }
            if copyCount < frameSize {
                for i in copyCount..<frameSize {
                    frame[i] = 0
                }
            }
            let written = opus_encode(encoder, &frame, Int32(frameSize), &encodedBuffer, Int32(maxPacketBytes))
            guard written > 0 else { throw invalid("Opus 编码失败（\(written)）") }
            packets.append(Data(encodedBuffer.prefix(Int(written))))
        }

        var output = Data()
        output.reserveCapacity(packets.reduce(128) { $0 + $1.count + 2 })

        // Page 0: BOS + OpusHead (19 bytes)
        var opusHead = Data()
        opusHead.append(head)
        opusHead.append(1) // version
        opusHead.append(1) // channels (mono)
        opusHead.appendLE(preSkip48k)
        opusHead.appendLE(UInt32(sampleRate))
        opusHead.appendLE(Int16(0)) // output gain
        opusHead.append(0) // channel mapping family 0
        output.append(makePage(flags: 0x02, granule: 0, serial: serial, sequence: 0, packets: [opusHead]))

        // Page 1: OpusTags
        let vendor = Data("声记 iPhone".utf8)
        var opusTags = Data()
        opusTags.append(tags)
        opusTags.appendLE(UInt32(vendor.count))
        opusTags.append(vendor)
        opusTags.appendLE(UInt32(0)) // user comment count
        output.append(makePage(flags: 0x00, granule: 0, serial: serial, sequence: 1, packets: [opusTags]))

        // Page 2+: Audio packets (up to 50 packets / 255 lacing segments per page)
        var sequence: UInt32 = 2
        var pagePackets: [Data] = []
        var pageLaces = 0
        var emittedPackets = 0

        for packet in packets {
            let packetLaces = packet.count / 255 + 1
            if !pagePackets.isEmpty && (pagePackets.count >= 50 || pageLaces + packetLaces > 255) {
                emittedPackets += pagePackets.count
                let granule = UInt64(emittedPackets) * 960
                output.append(makePage(flags: 0x00, granule: granule, serial: serial, sequence: sequence, packets: pagePackets))
                sequence += 1
                pagePackets.removeAll(keepingCapacity: true)
                pageLaces = 0
            }
            pagePackets.append(packet)
            pageLaces += packetLaces
        }

        // Final EOS page with accurate 48 kHz granule position
        let finalGranule = UInt64(preSkip48k) + UInt64(samples.count) * 3
        output.append(makePage(flags: 0x04, granule: finalGranule, serial: serial, sequence: sequence, packets: pagePackets))
        return output
    }

    private static func makePage(flags: UInt8, granule: UInt64, serial: UInt32,
                                 sequence: UInt32, packets: [Data]) -> Data {
        var laces: [UInt8] = []
        var bodyLength = 0
        for packet in packets {
            var remaining = packet.count
            while remaining >= 255 {
                laces.append(255)
                remaining -= 255
            }
            laces.append(UInt8(remaining))
            bodyLength += packet.count
        }

        var page = Data()
        page.reserveCapacity(27 + laces.count + bodyLength)
        page.append(capture)
        page.append(0) // Ogg capture pattern version
        page.append(flags)
        page.appendLE(granule)
        page.appendLE(serial)
        page.appendLE(sequence)
        page.appendLE(UInt32(0)) // CRC placeholder
        page.append(UInt8(laces.count))
        page.append(contentsOf: laces)
        for packet in packets {
            page.append(packet)
        }

        var crc: UInt32 = 0
        page.withUnsafeBytes { raw in
            for byte in raw {
                crc = (crc << 8) ^ crcTable[Int((crc >> 24) ^ UInt32(byte))]
            }
        }
        var crcLE = crc.littleEndian
        withUnsafeBytes(of: &crcLE) { bytes in
            page.replaceSubrange(22..<26, with: bytes)
        }
        return page
    }

    private static func invalid(_ message: String) -> WireError {
        .invalid("Ogg Opus：\(message)")
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
