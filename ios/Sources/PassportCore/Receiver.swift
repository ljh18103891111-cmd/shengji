import Foundation

public enum ReceiveAction: Equatable {
    case status(DeviceStatus)
    case saved(UInt64, UInt32)
    case duplicate(UInt64)
    case send(Control)
    case fault(String)
    case pause(String)
}

public final class Receiver {
    private final class Transfer {
        let begin: Begin
        let audio: IncomingAudio?
        var crc = CRC32()
        var received: UInt32 = 0
        var nextSpaceCheck: UInt32 = 32_768

        init(_ begin: Begin, audio: IncomingAudio?) {
            self.begin = begin
            self.audio = audio
        }
    }

    private let store: RecordingStore
    private let device: UUID
    private var active: Transfer?
    private var duplicate: UInt64?
    private var discard: UInt64?
    private var retries: [UInt64: Int] = [:]

    public init(store: RecordingStore, device: UUID) {
        self.store = store
        self.device = device
    }

    public var inFlight: UInt64? { active?.begin.item ?? discard }

    public func receive(_ data: Data) -> [ReceiveAction] {
        do {
            switch try Notice.parse(data) {
            case let .begin(begin): return try start(begin)
            case let .fragment(item, offset, bytes): return try append(item: item, offset: offset, bytes: bytes)
            case let .end(item): return try end(item)
            case let .status(status): return [.status(status)]
            }
        } catch let error as WireError {
            if let active {
                discard = active.begin.item
                self.active = nil
            }
            return [.fault(error.localizedDescription)]
        } catch {
            active = nil
            return [.pause("本机保存失败：\(storageError(error).localizedDescription)")]
        }
    }

    public func expire() -> [ReceiveAction] {
        guard let item = inFlight else { return [] }
        active = nil
        discard = nil
        return retry(item, reason: "等待条目数据超时")
    }

    private func start(_ begin: Begin) throws -> [ReceiveAction] {
        if let current = inFlight {
            active = nil
            discard = nil
            return retry(current, reason: "上一条目尚未结束，收到新的 BEGIN")
        }
        duplicate = nil
        do {
            try begin.validate()
        } catch {
            return [.pause("条目 \(begin.item) 的 BEGIN 无效：\(error.localizedDescription)")]
        }

        if let stored = try store.lookup(device: device, item: begin.item) {
            guard stored.begin == begin else {
                return [.pause("条目 \(begin.item) ID 冲突，保留本机原始记录")]
            }
            if stored.audio.map({ store.hasAudio($0, length: begin.length) }) ?? true {
                duplicate = begin.item
                return [.duplicate(begin.item), .send(.ack(begin.item))]
            }
        }

        try store.ensureSpace(for: begin.length)
        let audio = try begin.kind == .audio ? store.incoming() : nil
        active = Transfer(begin, audio: audio)
        return []
    }

    private func append(item: UInt64, offset: UInt32, bytes: Data) throws -> [ReceiveAction] {
        if duplicate == item || discard == item { return [] }
        guard let active, active.begin.item == item else {
            // A restored subscription can deliver the tail of the old transfer.
            return []
        }
        guard offset == active.received, UInt32(bytes.count) <= active.begin.length - active.received,
              let audio = active.audio else {
            discard = item
            self.active = nil
            return [.fault("条目 \(item) 有跳空、重叠或多余字节")]
        }
        if active.received + UInt32(bytes.count) >= active.nextSpaceCheck {
            try store.ensureSpace(for: active.begin.length - active.received)
            active.nextSpaceCheck += 32_768
        }
        try audio.handle.write(contentsOf: bytes)
        active.crc.append(bytes)
        active.received += UInt32(bytes.count)
        return []
    }

    private func end(_ item: UInt64) throws -> [ReceiveAction] {
        if duplicate == item {
            duplicate = nil
            return []
        }
        if discard == item {
            discard = nil
            return retry(item, reason: "分片不连续")
        }
        guard let active, active.begin.item == item else { return [] }
        self.active = nil
        let begin = active.begin
        guard active.received == begin.length, active.crc.value == begin.crc else {
            return retry(item, reason: "字节数或 CRC32 不一致")
        }
        if let incoming = active.audio {
            do {
                _ = try OggAudio.decode(incoming.url, samples: begin.samples)
            } catch let error as WireError {
                return retry(item, reason: error.localizedDescription)
            }
        }
        try store.persist(begin, device: device, incoming: active.audio)
        retries.removeValue(forKey: item)
        return [.saved(item, begin.samples), .send(.ack(item))]
    }

    private func retry(_ item: UInt64, reason: String) -> [ReceiveAction] {
        let attempts = (retries[item] ?? 0) + 1
        retries[item] = attempts
        let message = "条目 \(item)：\(reason)"
        if attempts <= 2 { return [.fault(message), .send(.retry(item))] }
        return [.pause(message + "，已达到本次连接的自动重传上限")]
    }
}
