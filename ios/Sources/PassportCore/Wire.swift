import Foundation

public enum ItemKind: UInt8, Codable, Sendable {
    case audio = 1, marker, start, stop, knownGap
}

public struct Begin: Codable, Equatable, Sendable {
    public let item: UInt64
    public let session: UInt64
    public let kind: ItemKind
    public let utc: UInt64
    public let offset: UInt64
    public let samples: UInt32
    public let length: UInt32
    public let crc: UInt32

    public init(item: UInt64, session: UInt64, kind: ItemKind, utc: UInt64,
                offset: UInt64, samples: UInt32, length: UInt32, crc: UInt32) {
        self.item = item
        self.session = session
        self.kind = kind
        self.utc = utc
        self.offset = offset
        self.samples = samples
        self.length = length
        self.crc = crc
    }

    func validate() throws {
        guard item != 0, session != 0, offset <= UInt64.max - UInt64(samples),
              kind != .start || offset == 0 else { throw WireError.invalid("BEGIN 元数据无效") }
        if kind == .audio {
            guard length > 0, length <= 16 * 1024 * 1024, samples > 0, samples <= 120 * 16_000 else {
                throw WireError.invalid("音频大小或时长无效")
            }
        } else {
            guard length == 0, crc == 0, (kind == .knownGap ? samples > 0 : samples == 0) else {
                throw WireError.invalid("空内容事件的长度、CRC 或样本数无效")
            }
        }
    }
}

public struct DeviceStatus: Equatable, Sendable {
    public let recording: Bool
    public let cacheCritical: Bool
    public let battery: UInt8?
    public let pending: UInt32
}

public enum Notice: Equatable, Sendable {
    case begin(Begin)
    case fragment(UInt64, UInt32, Data)
    case end(UInt64)
    case status(DeviceStatus)

    public static func parse(_ data: Data) throws -> Self {
        switch data.first {
        case 0x10 where data.count == 46:
            guard let kind = ItemKind(rawValue: data[data.startIndex + 17]) else {
                throw WireError.invalid("未知条目类型")
            }
            return .begin(Begin(item: data.le(1), session: data.le(9), kind: kind, utc: data.le(18),
                                offset: data.le(26), samples: data.le(34), length: data.le(38), crc: data.le(42)))
        case 0x11 where (14...514).contains(data.count):
            return .fragment(data.le(1), data.le(9), Data(data.dropFirst(13)))
        case 0x12 where data.count == 9:
            return .end(data.le(1))
        case 0x13 where data.count == 7:
            let state = data[data.startIndex + 1]
            let battery = data[data.startIndex + 2]
            guard battery <= 100 || battery == 255 else { throw WireError.invalid("STATUS 电量无效") }
            return .status(DeviceStatus(recording: state & 1 != 0, cacheCritical: state & 2 != 0,
                                        battery: battery == 255 ? nil : battery, pending: data.le(3)))
        default:
            throw WireError.invalid("通知操作码或包长无效（\(data.count) B）")
        }
    }
}

public enum WireError: LocalizedError, Sendable {
    case invalid(String)
    public var errorDescription: String? {
        switch self { case let .invalid(message): return message }
    }
}

public enum Control: Equatable, Sendable {
    case hello
    case time(UInt64)
    case ack(UInt64)
    case retry(UInt64)

    public var bytes: Data {
        switch self {
        case .hello: return Data([0, 1])
        case let .time(utc): return Self.encode(1, utc)
        case let .ack(item): return Self.encode(2, item)
        case let .retry(item): return Self.encode(3, item)
        }
    }

    private static func encode(_ opcode: UInt8, _ value: UInt64) -> Data {
        var data = Data([opcode])
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        return data
    }
}

extension Data {
    func le<T: FixedWidthInteger>(_ offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}

public struct CRC32: Sendable {
    private static let table: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { value, _ in
            (value >> 1) ^ (value & 1 == 0 ? 0 : 0xEDB88320)
        }
    }
    private var state = UInt32.max
    public var value: UInt32 { state ^ UInt32.max }

    public init() {}

    public mutating func append(_ bytes: Data) {
        bytes.withUnsafeBytes { raw in
            for byte in raw {
                state = (state >> 8) ^ Self.table[Int((state ^ UInt32(byte)) & 255)]
            }
        }
    }

    public static func compute(_ bytes: Data) -> UInt32 {
        var crc = CRC32()
        crc.append(bytes)
        return crc.value
    }
}
