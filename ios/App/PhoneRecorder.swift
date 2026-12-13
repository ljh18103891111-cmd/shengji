import AVFoundation
import Foundation
import os
import PassportCore
#if os(iOS)
import UIKit
#endif

@MainActor
final class PhoneRecorder: ObservableObject {
    nonisolated static let sampleRate: Int = 16_000
    nonisolated static let chunkSamples: Int = 64_000 // 4.0 seconds @ 16 kHz

    @Published private(set) var recording = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var markers = 0
    @Published private(set) var error: String?

    private enum RecorderEvent: Sendable {
        case audio([Int16])
        case marker(offset: UInt64, utc: UInt64)
    }

    private struct LiveMetrics {
        var capturedSamples: UInt64 = 0
        var smoothedLevel: Float = 0
    }

    private weak var sync: BluetoothSync?
    private let metrics = OSAllocatedUnfairLock(initialState: LiveMetrics())
    private var engine: AVAudioEngine?
    private var continuation: AsyncStream<RecorderEvent>.Continuation?
    private var workerTask: Task<Void, Never>?
    private var meterTimer: Timer?
    private var startDate: Date?
    private var activeSessionID: UInt64?
    private var starting = false
    private var stopping = false
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    init(sync: BluetoothSync? = nil) {
        self.sync = sync
        observeLifecycle()
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func toggle(sync: BluetoothSync? = nil) async {
        if recording {
            await stop()
        } else {
            await start(sync: sync)
        }
    }

    func start(sync overrideSync: BluetoothSync? = nil) async {
        if let overrideSync { self.sync = overrideSync }
        guard !recording, !starting, !stopping else { return }
        guard let sync = self.sync else {
            error = "录音存储未就绪，请稍后重试。"
            return
        }

        starting = true
        error = nil
        defer { starting = false }

        let granted = await requestMicrophonePermission()
        guard granted else { return }

        do {
            try configureAudioSession()
        } catch {
            self.error = "无法启动麦克风音频会话：\(error.localizedDescription)"
            deactivateAudioSession()
            return
        }

        let sessionInfo: (sessionID: UInt64, startItem: UInt64)
        do {
            sessionInfo = try await sync.startPhoneSession()
        } catch {
            self.error = "无法创建录音会话：\(error.localizedDescription)"
            deactivateAudioSession()
            return
        }

        let sessionID = sessionInfo.sessionID
        let startUTC = Self.utcNowMs()
        activeSessionID = sessionID
        markers = 0
        elapsed = 0
        audioLevel = 0
        startDate = Date()
        metrics.withLock { state in
            state.capturedSamples = 0
            state.smoothedLevel = 0
        }

        let (stream, streamContinuation) = AsyncStream.makeStream(of: RecorderEvent.self)
        continuation = streamContinuation

        let newEngine = AVAudioEngine()
        engine = newEngine
        do {
            try installTapAndStart(engine: newEngine, continuation: streamContinuation)
        } catch {
            streamContinuation.finish()
            continuation = nil
            engine = nil
            activeSessionID = nil
            startDate = nil
            try? await sync.stopPhoneSession(sessionID: sessionID, endOffset: 0, utc: Self.utcNowMs())
            deactivateAudioSession()
            self.error = "麦克风启动失败：\(error.localizedDescription)"
            return
        }

        workerTask = Task.detached(priority: .userInitiated) { [weak self] in
            await Self.runEncodingLoop(
                stream: stream,
                sync: sync,
                sessionID: sessionID,
                startUTC: startUTC
            ) { [weak self] failureMessage in
                Task { @MainActor [weak self] in
                    await self?.handlePipelineError(failureMessage)
                }
            }
        }

        recording = true
        startMeterTimer()
    }

    func stop() async {
        await stopInternal(reason: nil)
    }

    func addMarker() {
        guard recording, !stopping, let continuation else { return }
        let sampleOffset = currentCapturedSamples()
        markers += 1
        continuation.yield(.marker(offset: sampleOffset, utc: Self.utcNowMs()))
    }

    // MARK: - Stop & Cleanup

    private func stopInternal(reason: String?) async {
        guard recording || engine != nil || workerTask != nil else {
            if let reason { error = reason }
            return
        }
        guard !stopping else { return }
        stopping = true
        defer { stopping = false }

        stopMeterTimer()
        teardownEngine()

        continuation?.finish()
        continuation = nil

        let pendingWorker = workerTask
        workerTask = nil
        await pendingWorker?.value

        recording = false
        activeSessionID = nil
        startDate = nil
        audioLevel = 0
        if let reason { error = reason }

        deactivateAudioSession()
    }

    private func handlePipelineError(_ message: String) async {
        if recording || engine != nil {
            await stopInternal(reason: message)
        } else {
            error = message
        }
    }

    private func teardownEngine() {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
        }
        engine = nil
    }

    // MARK: - AVAudioEngine & Converter Pipeline

    private func installTapAndStart(engine: AVAudioEngine,
                                    continuation: AsyncStream<RecorderEvent>.Continuation) throws {
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(Self.sampleRate),
            channels: 1,
            interleaved: true
        ) else {
            throw WireError.invalid("无法创建 16 kHz 单声道音频格式")
        }

        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw WireError.invalid("当前音频输入设备不可用")
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw WireError.invalid("无法初始化音频采样率转换器")
        }

        let ratio = targetFormat.sampleRate / inputFormat.sampleRate
        let metricsBox = metrics

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            guard buffer.frameLength > 0 else { return }
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 256
            guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

            var supplied = false
            var convertError: NSError?
            let status = converter.convert(to: outputBuffer, error: &convertError) { _, outStatus in
                if supplied {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return buffer
            }

            guard status != .error, convertError == nil,
                  outputBuffer.frameLength > 0,
                  let int16Channels = outputBuffer.int16ChannelData else { return }

            let count = Int(outputBuffer.frameLength)
            let samples = Array(UnsafeBufferPointer(start: int16Channels[0], count: count))
            let level = Self.computeNormalizedLevel(samples)

            metricsBox.withLock { state in
                state.capturedSamples += UInt64(count)
                let alpha: Float = level > state.smoothedLevel ? 0.55 : 0.22
                state.smoothedLevel = state.smoothedLevel * (1 - alpha) + level * alpha
            }

            continuation.yield(.audio(samples))
        }

        engine.prepare()
        try engine.start()
    }

    private func handleEngineConfigurationChange() async {
        guard recording, !stopping, let engine, let continuation else { return }
        do {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            try installTapAndStart(engine: engine, continuation: continuation)
        } catch {
            await stopInternal(reason: "音频设备发生变化，已保存当前录音")
        }
    }

    // MARK: - Background Ogg Opus Encoder & Persistence

    private nonisolated static func runEncodingLoop(
        stream: AsyncStream<RecorderEvent>,
        sync: BluetoothSync,
        sessionID: UInt64,
        startUTC: UInt64,
        onError: @escaping @Sendable (String) -> Void
    ) async {
        var buffer: [Int16] = []
        buffer.reserveCapacity(chunkSamples + 4096)
        var committedSamples: UInt64 = 0
        var serial = UInt32.random(in: 1...UInt32.max)
        var hadFatalError = false

        func nextSerial() -> UInt32 {
            let current = serial
            serial = serial == UInt32.max ? 1 : serial &+ 1
            return current
        }

        func flushChunk(_ chunk: [Int16]) async throws {
            guard !chunk.isEmpty else { return }
            let ogg = try OggAudio.encode(chunk, serial: nextSerial())
            let chunkOffset = committedSamples
            let chunkUTC = startUTC + (chunkOffset * 1_000) / UInt64(sampleRate)
            try await sync.appendPhoneAudio(
                sessionID: sessionID,
                offset: chunkOffset,
                samples: UInt32(chunk.count),
                utc: chunkUTC,
                ogg: ogg
            )
            committedSamples += UInt64(chunk.count)
        }

        for await event in stream {
            if hadFatalError { continue }
            do {
                switch event {
                case let .audio(samples):
                    buffer.append(contentsOf: samples)
                    while buffer.count >= chunkSamples {
                        let chunk = Array(buffer.prefix(chunkSamples))
                        buffer.removeFirst(chunkSamples)
                        try await flushChunk(chunk)
                    }
                case let .marker(offset, utc):
                    try await sync.appendPhoneMarker(sessionID: sessionID, offset: offset, utc: utc)
                }
            } catch {
                hadFatalError = true
                onError("保存录音片段失败：\(error.localizedDescription)")
            }
        }

        // Flush any remaining partial audio chunk (< 4.0s) cleanly on stop.
        if !hadFatalError, !buffer.isEmpty {
            let trailing = buffer
            buffer.removeAll()
            do {
                try await flushChunk(trailing)
            } catch {
                onError("保存末尾录音失败：\(error.localizedDescription)")
            }
        }

        // Seal the session with SESSION_STOP so it appears cleanly in Timeline and Transcription.
        do {
            try await sync.stopPhoneSession(sessionID: sessionID, endOffset: committedSamples, utc: utcNowMs())
        } catch {
            if !hadFatalError {
                onError("保存录音结束标记失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - Meter Timer (Active Only While Recording)

    private func startMeterTimer() {
        stopMeterTimer()
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLiveMetrics()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private func stopMeterTimer() {
        meterTimer?.invalidate()
        meterTimer = nil
    }

    private func refreshLiveMetrics() {
        guard recording else {
            stopMeterTimer()
            return
        }
        let snapshot = metrics.withLock { $0 }
        let sampleDuration = Double(snapshot.capturedSamples) / Double(Self.sampleRate)
        let wallDuration = startDate.map { Date().timeIntervalSince($0) } ?? 0
        elapsed = max(sampleDuration, wallDuration)
        audioLevel = snapshot.smoothedLevel
    }

    private func currentCapturedSamples() -> UInt64 {
        let captured = metrics.withLock { $0.capturedSamples }
        if captured > 0 { return captured }
        return UInt64(max(0, elapsed) * Double(Self.sampleRate))
    }

    // MARK: - Permissions, Audio Session & Lifecycle Notifications

    private func requestMicrophonePermission() async -> Bool {
        #if os(iOS)
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            error = "请在系统“设置 → 隐私与安全性 → 麦克风”中允许声记访问麦克风。"
            return false
        case .undetermined:
            let granted = await AVAudioApplication.requestRecordPermission()
            if !granted {
                error = "未获得麦克风权限，无法开始本机录音。"
            }
            return granted
        @unknown default:
            let granted = await AVAudioApplication.requestRecordPermission()
            if !granted {
                error = "未获得麦克风权限，无法开始本机录音。"
            }
            return granted
        }
        #else
        return true
        #endif
    }

    private func configureAudioSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try? session.setPreferredSampleRate(Double(Self.sampleRate))
        try session.setActive(true)
        #endif
    }

    private func deactivateAudioSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func observeLifecycle() {
        let nc = NotificationCenter.default
        #if os(iOS)
        let interruption = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard let typeValue,
                  AVAudioSession.InterruptionType(rawValue: typeValue) == .began else { return }
            Task { @MainActor [weak self] in
                guard let self, self.recording else { return }
                await self.stopInternal(reason: "录音被系统中断，已保存已录制内容")
            }
        }

        let mediaReset = nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.recording else { return }
                await self.stopInternal(reason: "系统音频服务已重置，已保存已录制内容")
            }
        }

        let terminate = nc.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.recording else { return }
                self.stopMeterTimer()
                self.teardownEngine()
                self.continuation?.finish()
                self.continuation = nil
                self.recording = false
            }
        }

        let configChange = nc.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                guard let self, let engine = self.engine,
                      let sender = notification.object as? AVAudioEngine,
                      sender === engine else { return }
                await self.handleEngineConfigurationChange()
            }
        }

        observers = [interruption, mediaReset, terminate, configChange]
        #endif
    }

    private nonisolated static func computeNormalizedLevel(_ samples: [Int16]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSquares: Double = 0
        for sample in samples {
            let scaled = Double(sample) / 32_768.0
            sumSquares += scaled * scaled
        }
        let rms = sqrt(sumSquares / Double(samples.count))
        let db = 20.0 * log10(max(rms, 1e-5))
        return Float(min(max((db + 52.0) / 46.0, 0.0), 1.0))
    }

    private nonisolated static func utcNowMs() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince1970 * 1_000))
    }
}
