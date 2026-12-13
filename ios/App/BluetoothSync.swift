import CoreBluetooth
import Foundation
import OSLog
import PassportCore

struct NearbyCard: Identifiable {
    let id: UUID
    let name: String
    let rssi: Int
}

struct SyncState {
    var message = "正在准备蓝牙"
    var scanning = false
    var selected: UUID?
    var deviceName: String?
    var cards: [NearbyCard] = []
    var connected = false
    var status: DeviceStatus?
    var maxWriteCommand = 0
    var maxPacket = 0
    var throughputKBps: Double = 0
    var syncingItem: UInt64?
    var receivedBytesInWindow: Int = 0
    var log: [String] = []

    var lowBattery: Bool { (status?.battery ?? 100) < 20 }
}

// All mutable connection and recording-store state is accessed on the Bluetooth queue
// (after synchronous initialization in init, before CBCentralManager begins delivering callbacks).
final class BluetoothSync: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    static let demoDevice = UUID(uuidString: "50415353-504F-5254-4445-4D4F00000001")!
    static let phoneDevice = UUID(uuidString: "50415353-504F-5254-5048-4F4E45000001")!

    private struct DemoCapture: Decodable {
        let sequence: [Frame]
        struct Frame: Decodable { let kind: String; let hex: String }
    }

    private static let service = CBUUID(string: "a6d04120-f803-4aa1-a85a-1a674f6885c0")
    private static let control = CBUUID(string: "a6d04121-f803-4aa1-a85a-1a674f6885c0")
    private static let data = CBUUID(string: "a6d04122-f803-4aa1-a85a-1a674f6885c0")
    private static let preference = "passport.selectedPeripheral"
    private static let preferenceName = "passport.selectedPeripheralName"
    private static let logger = Logger(subsystem: "com.folotoy.aipassport.ios", category: "BLE")

    private let queue = DispatchQueue(label: "com.folotoy.aipassport.ble", qos: .userInitiated)
    private let onState: (SyncState) -> Void
    private let onRecordings: ([Recording]) -> Void
    private var central: CBCentralManager!
    private var store: RecordingStore?
    private var receiver: Receiver?
    private var state = SyncState()
    private var known: [UUID: CBPeripheral] = [:]
    private var peripheral: CBPeripheral?
    private var control: CBCharacteristic?
    private var data: CBCharacteristic?
    private var pending: [Control] = []
    private var writing: Control?
    private var subscribed = false
    private var streamArmed = false
    private var restoring = false
    private var paused = false
    private var attempts = 0
    private var reconnect: DispatchWorkItem?
    private var timer: DispatchSourceTimer?
    private var transferActivity: TimeInterval = 0
    private var lastTimeWrite: TimeInterval = 0
    private var handshakeDeadline: TimeInterval?
    private var writeDeadline: TimeInterval?
    private var latestBegin: Begin?
    private var lastPacket = 0
    private var recordsDirty = false
    private var diagnosticURL: URL?
    private var diagnosticSize = 0
    private var byteWindow: [(time: TimeInterval, bytes: Int)] = []
    private var lastThroughputPublish: TimeInterval = 0
    private var phoneNextItem: UInt64 = 1

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(onState: @escaping (SyncState) -> Void, onRecordings: @escaping ([Recording]) -> Void) {
        self.onState = onState
        self.onRecordings = onRecordings
        super.init()
        state.selected = UserDefaults.standard.string(forKey: Self.preference).flatMap(UUID.init(uuidString:))
        state.deviceName = UserDefaults.standard.string(forKey: Self.preferenceName)
        _ = openStore()
        // CoreBluetooth state restoration requires synchronous CBCentralManager instantiation
        // before application(_:didFinishLaunchingWithOptions:) returns.
        central = CBCentralManager(
            delegate: self,
            queue: queue,
            options: [CBCentralManagerOptionRestoreIdentifierKey: "aipassport.central.v1"]
        )
    }

    deinit {
        timer?.cancel()
        reconnect?.cancel()
    }

    // MARK: - BLE Control API

    func scan() {
        queue.async {
            self.stopSelection()
            self.state.cards = []
            self.known.removeAll()
            self.startScan()
        }
    }

    func select(_ id: UUID) {
        queue.async {
            guard let card = self.known[id] else { return }
            self.central.stopScan()
            self.state.scanning = false
            self.state.selected = id
            let name = self.state.cards.first(where: { $0.id == id })?.name ?? card.name ?? "AI Passport"
            self.updateDeviceName(name)
            self.paused = false
            self.attempts = 0
            UserDefaults.standard.set(id.uuidString, forKey: Self.preference)
            self.connect(card)
        }
    }

    func resume() {
        queue.async {
            self.paused = false
            self.attempts = 0
            if self.central.state == .poweredOn { self.connectSelected() }
        }
    }

    func pause() {
        queue.async { self.fail("后台接收已暂停", pause: true) }
    }

    func forgetDevice() {
        queue.async {
            self.central.stopScan()
            self.state.scanning = false
            self.stopSelection()
            self.state.cards = []
            self.known.removeAll()
            self.change("已忘记设备")
            self.record("已移除已保存的卡片配对记录")
            self.stopTimerIfIdle()
        }
    }

    func importDemo(completion: @escaping (Bool) -> Void) {
        queue.async {
            do {
                guard self.openStore(), let store = self.store,
                      let fixture = Bundle.main.url(forResource: "transfer-mtu64", withExtension: "json") else {
                    throw WireError.invalid("模拟样例不可用")
                }
                let capture = try JSONDecoder().decode(DemoCapture.self, from: Data(contentsOf: fixture))
                let receiver = Receiver(store: store, device: Self.demoDevice)
                for frame in capture.sequence where frame.kind != "PHONE_ACK_AFTER_PERSIST" {
                    var data = Data()
                    var index = frame.hex.startIndex
                    while index < frame.hex.endIndex {
                        let end = frame.hex.index(index, offsetBy: 2, limitedBy: frame.hex.endIndex) ?? frame.hex.endIndex
                        guard let byte = UInt8(frame.hex[index..<end], radix: 16) else {
                            throw WireError.invalid("模拟帧无效")
                        }
                        data.append(byte)
                        index = end
                    }
                    for action in receiver.receive(data) {
                        switch action {
                        case let .send(.ack(item)): try store.confirmACK(device: Self.demoDevice, item: item)
                        case let .fault(reason), let .pause(reason): throw WireError.invalid(reason)
                        default: break
                        }
                    }
                }
                self.record("共享样例导入完成（模拟）")
                self.refreshRecordings()
                DispatchQueue.main.async { completion(true) }
            } catch {
                self.record("共享样例导入失败：\(error.localizedDescription)")
                DispatchQueue.main.async { completion(false) }
            }
        }
    }

    func refresh() {
        queue.async { self.refreshRecordings() }
    }

    func recordingSessions() async throws -> [RecordingSession] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard self.openStore(), let store = self.store else {
                        throw StoreError.failure("录音库暂不可用")
                    }
                    continuation.resume(returning: RecordingSession.build(try store.recordings()))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func noteScene(_ phase: String) {
        queue.async { self.record("App 状态：\(phase)") }
    }

    func resyncTime() {
        queue.async {
            if self.state.connected { self.sendTime() }
        }
    }

    func toggleMark(_ row: Recording) {
        queue.async {
            do {
                try self.store?.setMarked(device: row.device, item: row.begin.item, marked: !row.marked)
                self.refreshRecordings()
            } catch { self.record("标记保存失败：\(error.localizedDescription)") }
        }
    }

    // MARK: - Storage Management API

    func deleteSession(device: UUID, session: UInt64, completion: ((Bool) -> Void)? = nil) {
        queue.async {
            do {
                guard self.openStore(), let store = self.store else {
                    throw StoreError.failure("录音库暂不可用")
                }
                try store.deleteSession(device: device, session: session)
                self.record("已删除会话 session=\(session)")
                self.refreshRecordings()
                DispatchQueue.main.async { completion?(true) }
            } catch {
                self.record("删除会话失败：\(error.localizedDescription)")
                DispatchQueue.main.async { completion?(false) }
            }
        }
    }

    func deleteDemoData(completion: ((Bool) -> Void)? = nil) {
        queue.async {
            do {
                guard self.openStore(), let store = self.store else {
                    throw StoreError.failure("录音库暂不可用")
                }
                try store.deleteDevice(device: Self.demoDevice)
                self.record("已清除模拟样例数据")
                self.refreshRecordings()
                DispatchQueue.main.async { completion?(true) }
            } catch {
                self.record("清除模拟样例失败：\(error.localizedDescription)")
                DispatchQueue.main.async { completion?(false) }
            }
        }
    }

    func cleanupOldAudio(days: Int, completion: ((Int) -> Void)? = nil) {
        queue.async {
            do {
                guard self.openStore(), let store = self.store else {
                    throw StoreError.failure("录音库暂不可用")
                }
                let removed = try store.deleteAudioOlderThan(days: days)
                self.record("已清理 \(days) 天前的 \(removed) 段原音")
                self.refreshRecordings()
                DispatchQueue.main.async { completion?(removed) }
            } catch {
                self.record("清理过期原音失败：\(error.localizedDescription)")
                DispatchQueue.main.async { completion?(0) }
            }
        }
    }

    func storageSummary() async -> StorageSummary? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard self.openStore(), let store = self.store else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: try? store.storageSummary(demoDevice: Self.demoDevice))
            }
        }
    }

    // MARK: - Local Phone Recording Hooks

    func startPhoneSession() async throws -> (sessionID: UInt64, startItem: UInt64) {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard self.openStore(), let store = self.store else {
                        throw StoreError.failure("录音库暂不可用")
                    }
                    let next = try store.nextLocalIDs(device: Self.phoneDevice)
                    let sessionID = max(1, next.session)
                    let startItem = max(self.phoneNextItem, max(1, next.item))
                    self.phoneNextItem = startItem + 1
                    let begin = Begin(
                        item: startItem,
                        session: sessionID,
                        kind: .start,
                        utc: Self.utcNowMs(),
                        offset: 0,
                        samples: 0,
                        length: 0,
                        crc: 0
                    )
                    try store.insertLocal(begin, device: Self.phoneDevice, audioData: nil)
                    self.record("开始本机录音 session=\(sessionID)")
                    self.refreshRecordings()
                    continuation.resume(returning: (sessionID: sessionID, startItem: startItem))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func appendPhoneAudio(sessionID: UInt64, offset: UInt64, samples: UInt32, utc: UInt64, ogg: Data) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard samples > 0, !ogg.isEmpty else {
                        throw WireError.invalid("本机录音音频片段为空")
                    }
                    guard self.openStore(), let store = self.store else {
                        throw StoreError.failure("录音库暂不可用")
                    }
                    let item = try self.nextPhoneItem(in: store)
                    let begin = Begin(
                        item: item,
                        session: sessionID,
                        kind: .audio,
                        utc: utc,
                        offset: offset,
                        samples: samples,
                        length: UInt32(ogg.count),
                        crc: CRC32.compute(ogg)
                    )
                    try store.insertLocal(begin, device: Self.phoneDevice, audioData: ogg)
                    self.refreshRecordings()
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func appendPhoneMarker(sessionID: UInt64, offset: UInt64, utc: UInt64) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard self.openStore(), let store = self.store else {
                        throw StoreError.failure("录音库暂不可用")
                    }
                    let item = try self.nextPhoneItem(in: store)
                    let begin = Begin(
                        item: item,
                        session: sessionID,
                        kind: .marker,
                        utc: utc,
                        offset: offset,
                        samples: 0,
                        length: 0,
                        crc: 0
                    )
                    try store.insertLocal(begin, device: Self.phoneDevice, audioData: nil)
                    self.refreshRecordings()
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stopPhoneSession(sessionID: UInt64, endOffset: UInt64, utc: UInt64) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard self.openStore(), let store = self.store else {
                        throw StoreError.failure("录音库暂不可用")
                    }
                    let item = try self.nextPhoneItem(in: store)
                    let begin = Begin(
                        item: item,
                        session: sessionID,
                        kind: .stop,
                        utc: utc,
                        offset: endOffset,
                        samples: 0,
                        length: 0,
                        crc: 0
                    )
                    try store.insertLocal(begin, device: Self.phoneDevice, audioData: nil)
                    self.record("结束本机录音 session=\(sessionID) samples=\(endOffset)")
                    self.refreshRecordings()
                    continuation.resume(returning: ())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Store & Diagnostics

    private func nextPhoneItem(in store: RecordingStore) throws -> UInt64 {
        let next = try store.nextLocalIDs(device: Self.phoneDevice)
        let item = max(phoneNextItem, max(1, next.item))
        phoneNextItem = item + 1
        return item
    }

    private func openStore() -> Bool {
        if store != nil { return true }
        do {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
            let passport = root.appendingPathComponent("AI Passport", isDirectory: true)
            store = try RecordingStore(root: passport)
            let diagnostic = passport.appendingPathComponent("Sync.log")
            diagnosticURL = diagnostic
            if let old = try? Data(contentsOf: diagnostic) {
                diagnosticSize = old.count
                state.log = String(decoding: old, as: UTF8.self).split(separator: "\n").suffix(600).map(String.init)
            }
            refreshRecordings()
            return true
        } catch {
            change("录音库暂不可用：\(error.localizedDescription)")
            return false
        }
    }

    private func refreshRecordings() {
        do {
            guard let store else { return }
            let rows = try store.recordings()
            recordsDirty = false
            DispatchQueue.main.async { [onRecordings] in onRecordings(rows) }
        } catch { record("读取录音库失败：\(error.localizedDescription)") }
    }

    private func updateDeviceName(_ name: String?) {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
        if state.deviceName != trimmed {
            state.deviceName = trimmed
            UserDefaults.standard.set(trimmed, forKey: Self.preferenceName)
        }
    }

    private func change(_ message: String) {
        state.message = message
        publish()
    }

    private func publish() {
        let snapshot = state
        DispatchQueue.main.async { [onState] in onState(snapshot) }
    }

    private func record(_ message: String) {
        Self.logger.info("\(message, privacy: .public)")
        let line = "\(Date().ISO8601Format()) \(message)"
        state.log.append(line)
        if state.log.count > 600 { state.log.removeFirst(state.log.count - 600) }
        writeDiagnostic(line)
        publish()
    }

    private func writeDiagnostic(_ line: String) {
        guard let diagnosticURL else { return }
        do {
            let bytes = Data((line + "\n").utf8)
            if diagnosticSize == 0 || diagnosticSize + bytes.count > 256 * 1024 {
                let recent = Data((state.log.joined(separator: "\n") + "\n").utf8)
                #if os(iOS)
                try recent.write(to: diagnosticURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                #else
                try recent.write(to: diagnosticURL, options: .atomic)
                #endif
                diagnosticSize = recent.count
            } else {
                let file = try FileHandle(forWritingTo: diagnosticURL)
                defer { try? file.close() }
                try file.seekToEnd()
                try file.write(contentsOf: bytes)
                diagnosticSize += bytes.count
            }
        } catch {
            Self.logger.error("诊断日志落盘失败：\(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Timer Lifecycle (Zero Idle Polling)

    private func ensureTimerRunning() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + 1, repeating: 1)
        source.setEventHandler { [weak self] in self?.tick() }
        timer = source
        source.resume()
    }

    private func stopTimerIfIdle() {
        let idle = peripheral == nil
            && reconnect == nil
            && !recordsDirty
            && byteWindow.isEmpty
            && state.throughputKBps == 0
            && state.syncingItem == nil
        guard idle else { return }
        timer?.cancel()
        timer = nil
    }

    // MARK: - BLE Connection & Handshake

    private func stopSelection() {
        paused = false
        state.selected = nil
        state.deviceName = nil
        UserDefaults.standard.removeObject(forKey: Self.preference)
        UserDefaults.standard.removeObject(forKey: Self.preferenceName)
        reconnect?.cancel()
        reconnect = nil
        if let peripheral, peripheral.state != .disconnected {
            central.cancelPeripheralConnection(peripheral)
        }
        peripheral = nil
        clearTransfer()
        stopTimerIfIdle()
    }

    private func startScan() {
        guard central.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: [Self.service])
        state.scanning = true
        change("正在查找 AI Passport 卡片")
    }

    private func connectSelected() {
        guard central.state == .poweredOn, !paused, let id = state.selected, openStore() else { return }
        if let card = peripheral {
            switch card.state {
            case .connected:
                if !state.connected && handshakeDeadline == nil {
                    resumeRestoredConnection(card)
                }
                return
            case .connecting:
                ensureTimerRunning()
                return
            default:
                break
            }
        }
        if let card = known[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first {
            connect(card)
        } else {
            startScan()
        }
    }

    private func connect(_ card: CBPeripheral) {
        guard central.state == .poweredOn, !paused, openStore() else { return }
        reconnect?.cancel()
        reconnect = nil
        central.stopScan()
        state.scanning = false
        peripheral = card
        card.delegate = self
        updateDeviceName(card.name)
        ensureTimerRunning()
        change("正在连接卡片")
        if card.state == .connected {
            resumeRestoredConnection(card)
        } else if card.state == .disconnected {
            central.connect(card)
        }
    }

    private func resumeRestoredConnection(_ card: CBPeripheral) {
        guard let store else { return }
        peripheral = card
        card.delegate = self
        updateDeviceName(card.name)
        ensureTimerRunning()

        if let service = card.services?.first(where: { $0.uuid == Self.service }),
           let ctrl = service.characteristics?.first(where: { $0.uuid == Self.control }),
           ctrl.properties.contains(.write),
           let dataChar = service.characteristics?.first(where: { $0.uuid == Self.data }),
           dataChar.properties.contains(.notify) {
            clearTransfer()
            receiver = Receiver(store: store, device: card.identifier)
            control = ctrl
            data = dataChar
            handshakeDeadline = now + 75
            state.maxWriteCommand = 0
            state.maxPacket = 0
            if dataChar.isNotifying {
                subscribed = true
                restoring = true
                change("正在恢复卡片会话")
                record("复用已恢复的服务与通知订阅，直接续传握手")
                advanceHandshake()
            } else {
                change("正在订阅加密通知。如弹出配对，请输入卡片屏幕上的六位码。")
                record("复用已恢复的服务，重新订阅数据通知")
                card.setNotifyValue(true, for: dataChar)
            }
            return
        }

        discover(card)
    }

    private func discover(_ card: CBPeripheral) {
        guard let store else { return }
        clearTransfer()
        receiver = Receiver(store: store, device: card.identifier)
        handshakeDeadline = now + 75
        state.maxWriteCommand = 0
        state.maxPacket = 0
        ensureTimerRunning()
        change("正在发现 BLE 服务")
        record("连接建立，开始服务发现")
        card.discoverServices([Self.service])
    }

    private func clearTransfer() {
        receiver = nil
        control = nil
        data = nil
        pending.removeAll()
        writing = nil
        state.connected = false
        state.status = nil
        state.throughputKBps = 0
        state.syncingItem = nil
        state.receivedBytesInWindow = 0
        byteWindow.removeAll()
        lastThroughputPublish = 0
        subscribed = false
        streamArmed = false
        restoring = false
        handshakeDeadline = nil
        writeDeadline = nil
        latestBegin = nil
        transferActivity = 0
        lastPacket = 0
    }

    private func retryConnection(_ why: String) {
        clearTransfer()
        record(why)
        guard !paused, state.selected != nil, central.state == .poweredOn else {
            stopTimerIfIdle()
            return
        }
        reconnect?.cancel()
        let delay = min(30.0, pow(2, Double(attempts)))
        attempts = min(attempts + 1, 5)
        change("连接中断，\(Int(delay)) 秒后重连")
        let work = DispatchWorkItem { [weak self] in
            self?.reconnect = nil
            self?.connectSelected()
        }
        reconnect = work
        ensureTimerRunning()
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func fail(_ message: String, pause: Bool) {
        paused = pause
        clearTransfer()
        change(message)
        record(message)
        if recordsDirty { refreshRecordings() }
        if let peripheral, peripheral.state != .disconnected {
            central.cancelPeripheralConnection(peripheral)
        } else {
            peripheral = nil
            if !pause {
                retryConnection(message)
            } else {
                stopTimerIfIdle()
            }
        }
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if state.selected == nil { change("蓝牙就绪") }
            else { connectSelected() }
        case .poweredOff, .resetting, .unauthorized, .unsupported:
            state.scanning = false
            clearTransfer()
            stopTimerIfIdle()
            switch central.state {
            case .poweredOff: change("请在设置中开启蓝牙")
            case .unauthorized: change("请在设置中允许 AI Passport 使用蓝牙")
            case .unsupported: change("当前设备无法使用 Core Bluetooth")
            default: change("蓝牙正在重置")
            }
        default:
            change("正在准备蓝牙")
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let cards = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] else { return }
        for card in cards {
            guard card.identifier == state.selected else {
                if card.state != .disconnected { central.cancelPeripheralConnection(card) }
                continue
            }
            known[card.identifier] = card
            peripheral = card
            card.delegate = self
            updateDeviceName(card.name)
            ensureTimerRunning()
            if card.state == .connected {
                record("系统交回已连接的卡片，无断连恢复后台链路")
                if central.state == .poweredOn {
                    resumeRestoredConnection(card)
                }
            } else if card.state == .connecting {
                record("系统交回正在连接中的卡片")
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover card: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        known[card.identifier] = card
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? card.name ?? "AI Passport"
        if card.identifier == state.selected {
            updateDeviceName(name)
            connect(card)
            return
        }
        guard state.selected == nil else { return }
        state.cards.removeAll { $0.id == card.identifier }
        state.cards.append(NearbyCard(id: card.identifier, name: name, rssi: RSSI.intValue))
        state.cards.sort { $0.rssi > $1.rssi }
        publish()
    }

    func centralManager(_ central: CBCentralManager, didConnect card: CBPeripheral) {
        guard card.identifier == state.selected, !paused else {
            central.cancelPeripheralConnection(card)
            return
        }
        peripheral = card
        card.delegate = self
        updateDeviceName(card.name)
        discover(card)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect card: CBPeripheral, error: Error?) {
        guard peripheral === card else { return }
        peripheral = nil
        retryConnection("连接失败：\(describe(error))")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral card: CBPeripheral, error: Error?) {
        guard peripheral === card else { return }
        peripheral = nil
        if let partial = receiver?.inFlight { record("断线清除半包 item=\(partial)") }
        if recordsDirty { refreshRecordings() }
        retryConnection("蓝牙断开：\(describe(error))")
    }

    // MARK: - CBPeripheralDelegate

    func peripheral(_ card: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === card, receiver != nil else { return }
        guard error == nil, let service = card.services?.first(where: { $0.uuid == Self.service }) else {
            fail("发现服务失败：\(describe(error))", pause: error == nil)
            return
        }
        card.discoverCharacteristics([Self.control, Self.data], for: service)
    }

    func peripheral(_ card: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === card, receiver != nil else { return }
        let control = service.characteristics?.first { $0.uuid == Self.control }
        let data = service.characteristics?.first { $0.uuid == Self.data }
        guard error == nil, let control, control.properties.contains(.write),
              let data, data.properties.contains(.notify) else {
            fail("卡片缺少 v1 写入或通知特征：\(describe(error))", pause: error == nil)
            return
        }
        self.control = control
        self.data = data
        if data.isNotifying {
            subscribed = true
            restoring = true
            record("数据通知已处于订阅状态")
            advanceHandshake()
        } else {
            change("正在订阅加密通知。如弹出配对，请输入卡片屏幕上的六位码。")
            record("调用 setNotifyValue(true)")
            card.setNotifyValue(true, for: data)
        }
    }

    func peripheral(_ card: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === card, data === characteristic, receiver != nil else { return }
        guard error == nil, characteristic.isNotifying else {
            fail("订阅失败，请确认卡片配对：\(describe(error))", pause: true)
            return
        }
        subscribed = true
        record("通知订阅成功")
        advanceHandshake()
    }

    private func advanceHandshake() {
        guard let card = peripheral, subscribed, !streamArmed,
              writing == nil, !pending.contains(.hello), handshakeDeadline != nil else { return }
        let commandLimit = card.maximumWriteValueLength(for: .withoutResponse)
        state.maxWriteCommand = commandLimit
        // Core Bluetooth manages ATT exchange. The write-command capacity is an
        // ATT payload proxy. The actual negotiated MTU is logged on the card.
        guard commandLimit >= 61 else { return }
        record("写入容量 withoutResponse=\(commandLimit) B withResponse=\(card.maximumWriteValueLength(for: .withResponse)) B")
        send(.hello)
    }

    private func send(_ command: Control) {
        if command == writing || pending.contains(command) { return }
        pending.append(command)
        drainWrites()
    }

    private func drainWrites() {
        guard writing == nil, let card = peripheral, let control, !pending.isEmpty else { return }
        let command = pending.removeFirst()
        writing = command
        writeDeadline = now + 15
        card.writeValue(command.bytes, for: control, type: .withResponse)
    }

    private func sendTime() {
        if case .time = writing { return }
        if pending.contains(where: { if case .time = $0 { return true }; return false }) { return }
        send(.time(Self.utcNowMs()))
    }

    func peripheral(_ card: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === card, control === characteristic, let command = writing else { return }
        writing = nil
        writeDeadline = nil
        if let error {
            let ns = error as NSError
            let auth = ns.domain == CBATTErrorDomain && [5, 8, 12, 15].contains(ns.code)
            fail("控制写入 \(command) 失败：\(describe(error))", pause: auth)
            return
        }
        switch command {
        case .hello:
            record("HELLO v1 写入成功")
            streamArmed = true
            restoring = false
            sendTime()
        case .time:
            lastTimeWrite = now
            if !state.connected {
                handshakeDeadline = nil
                state.connected = true
                attempts = 0
                change("已连接，接收录音中")
                record("TIME_SYNC 写入成功，链路已就绪")
                do {
                    for item in try store?.pendingACKs(device: card.identifier) ?? [] { send(.ack(item)) }
                } catch { fail("恢复 ACK 失败：\(error.localizedDescription)", pause: true) }
            } else {
                record("TIME_SYNC 刷新")
            }
        case let .ack(item):
            do {
                try store?.confirmACK(device: card.identifier, item: item)
                recordsDirty = true
                ensureTimerRunning()
                record("ACK 写入成功 item=\(item)")
            } catch { fail("ACK 状态保存失败：\(error.localizedDescription)", pause: true) }
        case let .retry(item):
            record("RETRANSMIT 写入成功 item=\(item)")
        }
        drainWrites()
    }

    func peripheral(_ card: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === card, data === characteristic, let receiver else { return }
        guard error == nil, let value = characteristic.value else {
            fail("蓝牙通知失败：\(describe(error))", pause: false)
            return
        }
        let timestamp = now
        if value.count > state.maxPacket {
            state.maxPacket = value.count
            record("实收通知最大长度 \(value.count) B")
        }
        if value.first == 0x10, case let .begin(begin) = try? Notice.parse(value) {
            latestBegin = begin
            lastPacket = 0
        } else if value.first == 0x11 {
            lastPacket = max(lastPacket, value.count)
        }
        guard streamArmed || value.first == 0x13 else {
            if restoring { return }
            fail("握手完成前收到录音通知", pause: true)
            return
        }
        if value.first != 0x13 {
            transferActivity = timestamp
            recordThroughputSample(bytes: value.count, at: timestamp)
        }
        let previousSyncing = state.syncingItem
        handle(receiver.receive(value))
        state.syncingItem = receiver.inFlight
        if state.syncingItem != previousSyncing || timestamp - lastThroughputPublish >= 0.25 {
            lastThroughputPublish = timestamp
            publish()
        }
        if state.connected, timestamp - lastTimeWrite >= 540 { sendTime() }
    }

    private func recordThroughputSample(bytes: Int, at timestamp: TimeInterval) {
        byteWindow.append((time: timestamp, bytes: bytes))
        pruneThroughputWindow(at: timestamp)
    }

    @discardableResult
    private func pruneThroughputWindow(at timestamp: TimeInterval) -> Bool {
        let cutoff = timestamp - 2.0
        while let first = byteWindow.first, first.time < cutoff {
            byteWindow.removeFirst()
        }
        let total = byteWindow.reduce(0) { $0 + $1.bytes }
        let newKBps: Double
        if let first = byteWindow.first, total > 0 {
            let span = min(2.0, max(0.5, timestamp - first.time))
            newKBps = Double(total) / span / 1024.0
        } else {
            newKBps = 0
        }
        let changed = state.receivedBytesInWindow != total || abs(state.throughputKBps - newKBps) >= 0.05
        state.receivedBytesInWindow = total
        state.throughputKBps = newKBps
        return changed
    }

    private func handle(_ actions: [ReceiveAction]) {
        for action in actions {
            switch action {
            case let .status(status):
                if state.status != status {
                    state.status = status
                    record("STATUS pending=\(status.pending) recording=\(status.recording ? 1 : 0) battery=\(status.battery.map(String.init) ?? "未知")")
                }
            case let .saved(item, samples):
                recordsDirty = true
                ensureTimerRunning()
                let begin = latestBegin
                record("已提交 item=\(item) session=\(begin?.session ?? 0) type=\(begin?.kind.rawValue ?? 0) offset=\(begin?.offset ?? 0) samples=\(samples) bytes=\(begin?.length ?? 0) fragmentMax=\(lastPacket)")
            case let .duplicate(item): record("重复条目 item=\(item)，补发 ACK")
            case let .send(command): send(command)
            case let .fault(reason): record(reason)
            case let .pause(reason): fail(reason, pause: true)
            }
        }
    }

    private func tick() {
        if recordsDirty { refreshRecordings() }

        let timestamp = now
        let throughputChanged = pruneThroughputWindow(at: timestamp)
        let currentSyncing = receiver?.inFlight
        let syncingChanged = state.syncingItem != currentSyncing
        state.syncingItem = currentSyncing
        if throughputChanged || syncingChanged {
            publish()
        }

        // Skip connection/timeout work when disconnected and not retrying.
        guard peripheral != nil || reconnect != nil else {
            stopTimerIfIdle()
            return
        }

        if let deadline = handshakeDeadline {
            if timestamp > deadline {
                let reason = data?.isNotifying == true && state.maxWriteCommand < 61
                    ? "ATT 写入容量不足（\(state.maxWriteCommand) B），请核对卡片的 MTU 日志"
                    : "配对或 BLE 握手超时，请核对卡片屏幕"
                fail(reason, pause: true)
                return
            }
            advanceHandshake()
        }
        if let writeDeadline, timestamp > writeDeadline {
            fail("控制写入等待回调超时", pause: false)
            return
        }
        if let receiver, receiver.inFlight != nil, timestamp - transferActivity > 20 {
            handle(receiver.expire())
            state.syncingItem = receiver.inFlight
            publish()
        }
        if state.connected, timestamp - lastTimeWrite >= 540 { sendTime() }
    }

    // MARK: - Helpers

    private func describe(_ error: Error?) -> String {
        guard let error = error as NSError? else { return "无系统错误码" }
        return "\(error.domain) \(error.code) \(error.localizedDescription)"
    }

    private static func utcNowMs() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
    }
}
