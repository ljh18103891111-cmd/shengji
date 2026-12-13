import AVFoundation
import Foundation
import MediaPlayer
import PassportCore

@MainActor
final class Playback: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let supportedRates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]
    private static let rateKey = "passport.playbackRate"
    private static let sampleRate: Double = 16_000

    private struct TrackItem {
        let recording: Recording
        let trackStart: TimeInterval
        let duration: TimeInterval
        let sampleStart: UInt64
        let sampleEnd: UInt64
        let sessionID: String
        let date: Date
    }

    @Published private(set) var activeID: String?
    @Published private(set) var error: String?
    @Published private(set) var currentDate: Date?
    @Published private(set) var playing = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var segmentIndex = 0
    @Published private(set) var segmentCount = 0
    @Published private(set) var title: String = ""
    @Published private(set) var activeSessionID: String?
    @Published private(set) var currentSample: UInt64 = 0
    @Published private(set) var rate: Float = 1.0

    var progress: Double { duration > 0 ? min(max(elapsed / duration, 0), 1) : 0 }

    var activeRecording: Recording? {
        guard activeID != nil, track.indices.contains(segmentIndex) else { return nil }
        return track[segmentIndex].recording
    }

    private var track: [TrackItem] = []
    private var player: AVAudioPlayer?
    private var clock: Timer?
    private var decoding: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var prefetched: (index: Int, data: Data)?
    private var playGeneration: UInt64 = 0
    private var resumeAfterInterruption = false
    private var sessionActive = false
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var remoteTargets: [(MPRemoteCommand, Any)] = []

    #if DEBUG
    private let silentTestPlayback = ProcessInfo.processInfo.environment["PASSPORT_UI_TEST_SILENT_PLAYBACK"] == "1"
    #else
    private let silentTestPlayback = false
    #endif

    override init() {
        super.init()
        let saved = UserDefaults.standard.object(forKey: Self.rateKey) as? NSNumber
        rate = Self.normalizeRate(saved?.floatValue ?? 1.0)
        #if os(iOS)
        if !silentTestPlayback {
            setupRemoteCommands()
            observeAudioSession()
        }
        #endif
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        #if os(iOS)
        for (command, target) in remoteTargets {
            command.removeTarget(target)
        }
        #endif
    }

    func play(_ entries: [Recording], title: String? = nil, at start: TimeInterval = 0) {
        let valid = entries.filter { $0.audio != nil && $0.begin.samples > 0 }
        guard !valid.isEmpty else {
            stop()
            return
        }

        if activeID != nil, !track.isEmpty {
            if isExactTrack(valid) {
                if let custom = title, !custom.isEmpty { self.title = custom }
                seek(start)
                if !playing { resume() }
                return
            }
            if let matchIndex = matchingSuffixIndex(for: valid) {
                if let custom = title, !custom.isEmpty { self.title = custom }
                let targetTime = track[matchIndex].trackStart + max(0, start)
                seek(targetTime)
                if !playing { resume() }
                return
            }
        }

        startNewTrack(valid, title: title, at: start)
    }

    func toggle(_ entries: [Recording], at start: TimeInterval = 0) {
        let valid = entries.filter { $0.audio != nil && $0.begin.samples > 0 }
        guard !valid.isEmpty else {
            stop()
            return
        }

        if activeID != nil, !track.isEmpty {
            if isExactTrack(valid) {
                if start <= 0.001 {
                    stop()
                } else {
                    seek(start)
                    if !playing { resume() }
                }
                return
            }
            if let matchIndex = matchingSuffixIndex(for: valid) {
                if start <= 0.001 && matchIndex == segmentIndex && activeID == valid.first?.id && valid.count == track.count {
                    stop()
                } else {
                    let targetTime = track[matchIndex].trackStart + max(0, start)
                    seek(targetTime)
                    if !playing { resume() }
                }
                return
            }
        }

        startNewTrack(valid, title: nil, at: start)
    }

    func pauseOrResume() {
        if playing {
            pause()
        } else {
            resume()
        }
    }

    func pause() {
        resumeAfterInterruption = false
        stopClock()
        if let player {
            player.pause()
            if track.indices.contains(segmentIndex) {
                let item = track[segmentIndex]
                elapsed = min(max(item.trackStart + player.currentTime, 0), duration)
                currentSample = Self.sampleOffset(for: item, localTime: player.currentTime)
            }
        }
        playing = false
        updateNowPlayingInfo()
    }

    func resume() {
        guard activeID != nil, !track.isEmpty else { return }
        if let player {
            do {
                try activateAudioSession(force: true)
                player.enableRate = true
                player.rate = rate
                guard player.play() else {
                    error = "无法恢复原音播放"
                    return
                }
                playing = true
                error = nil
                startClock()
                updateNowPlayingInfo()
            } catch {
                self.error = error.localizedDescription
            }
        } else if decoding == nil, track.indices.contains(segmentIndex) {
            let localOffset = max(0, elapsed - track[segmentIndex].trackStart)
            loadSegment(segmentIndex, localOffset: localOffset, autoPlay: true)
        }
    }

    func stop() {
        resetInternal(deactivateSession: true)
    }

    func seek(_ seconds: TimeInterval) {
        guard !track.isEmpty else { return }
        let target = clampSeekTime(seconds)
        let (index, localOffset) = locate(time: target)
        let item = track[index]

        if index == segmentIndex, let player {
            let safeLocal = min(max(0, localOffset), max(0, player.duration - 0.005))
            player.currentTime = safeLocal
            elapsed = min(max(item.trackStart + safeLocal, 0), duration)
            currentSample = Self.sampleOffset(for: item, localTime: safeLocal)
            updateNowPlayingInfo()
            return
        }

        let shouldPlay = playing
        loadSegment(index, localOffset: localOffset, autoPlay: shouldPlay)
    }

    func skip(by delta: TimeInterval) {
        guard !track.isEmpty else { return }
        seek(elapsed + delta)
    }

    func setRate(_ newRate: Float) {
        let normalized = Self.normalizeRate(newRate)
        rate = normalized
        UserDefaults.standard.set(normalized, forKey: Self.rateKey)
        if let player {
            let wasPlaying = player.isPlaying
            player.enableRate = true
            player.rate = normalized
            if !wasPlaying && player.isPlaying {
                player.pause()
            }
        }
        if activeID != nil {
            updateNowPlayingInfo()
        }
    }

    func cycleRate() {
        let index = Self.supportedRates.firstIndex(of: rate) ?? 1
        let next = Self.supportedRates[(index + 1) % Self.supportedRates.count]
        setRate(next)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, player === self.player else { return }
            if flag {
                let nextIndex = self.segmentIndex + 1
                if nextIndex < self.track.count {
                    self.loadSegment(nextIndex, localOffset: 0, autoPlay: true)
                } else {
                    self.finishTrack()
                }
            } else {
                self.error = "原音播放中断"
                self.stop()
            }
        }
    }

    /// Rewind to the start in a paused state when the final segment finishes so users can replay or scrub immediately.
    private func finishTrack() {
        stopClock()
        playing = false
        resumeAfterInterruption = false
        guard let first = track.first else {
            stop()
            return
        }
        if track.count == 1, let player {
            player.pause()
            player.currentTime = 0
        } else {
            player?.delegate = nil
            player?.stop()
            player = nil
        }
        segmentIndex = 0
        activeID = first.recording.id
        activeSessionID = first.sessionID
        currentDate = first.date
        elapsed = 0
        currentSample = first.sampleStart
        updateNowPlayingInfo()
    }

    // MARK: - Track Management

    private func startNewTrack(_ valid: [Recording], title customTitle: String?, at start: TimeInterval) {
        resetInternal(deactivateSession: false)
        sessionActive = false
        error = nil

        var items: [TrackItem] = []
        items.reserveCapacity(valid.count)
        var cursor: TimeInterval = 0
        for row in valid {
            let segDuration = Double(row.begin.samples) / Self.sampleRate
            let date = row.begin.utc == 0
                ? row.received
                : Date(timeIntervalSince1970: Double(row.begin.utc) / 1_000)
            let sessionID = "\(row.device.uuidString)/\(row.begin.session)"
            items.append(TrackItem(
                recording: row,
                trackStart: cursor,
                duration: segDuration,
                sampleStart: row.begin.offset,
                sampleEnd: row.begin.offset + UInt64(row.begin.samples),
                sessionID: sessionID,
                date: date
            ))
            cursor += segDuration
        }

        track = items
        duration = cursor
        segmentCount = items.count
        title = (customTitle?.isEmpty == false) ? customTitle! : Self.defaultTitle(for: items[0].date)

        let target = clampSeekTime(start)
        let (index, localOffset) = locate(time: target)
        loadSegment(index, localOffset: localOffset, autoPlay: true)
    }

    private func resetInternal(deactivateSession: Bool) {
        playGeneration &+= 1
        decoding?.cancel()
        decoding = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetched = nil
        stopClock()
        player?.delegate = nil
        player?.stop()
        player = nil
        track.removeAll()
        activeID = nil
        activeSessionID = nil
        currentDate = nil
        title = ""
        elapsed = 0
        duration = 0
        currentSample = 0
        segmentIndex = 0
        segmentCount = 0
        playing = false
        resumeAfterInterruption = false

        #if os(iOS)
        if !silentTestPlayback {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            updateRemoteCommandsEnabled(active: false)
            if deactivateSession {
                sessionActive = false
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        #endif
    }

    private func loadSegment(_ index: Int, localOffset: TimeInterval, autoPlay: Bool) {
        guard track.indices.contains(index) else {
            stop()
            return
        }

        playGeneration &+= 1
        let generation = playGeneration
        decoding?.cancel()
        decoding = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        stopClock()
        player?.delegate = nil
        player?.stop()
        player = nil

        let item = track[index]
        let safeLocal = min(max(0, localOffset), max(0, item.duration - 0.005))
        segmentIndex = index
        activeID = item.recording.id
        activeSessionID = item.sessionID
        currentDate = item.date
        elapsed = min(max(item.trackStart + safeLocal, 0), duration)
        currentSample = Self.sampleOffset(for: item, localTime: safeLocal)
        error = nil

        if let cached = prefetched, cached.index == index {
            prefetched = nil
            do {
                try startPlayer(with: cached.data, item: item, localOffset: safeLocal,
                                autoPlay: autoPlay, generation: generation)
            } catch {
                self.error = error.localizedDescription
                stop()
            }
            return
        }

        if prefetched?.index != index + 1 {
            prefetched = nil
        }

        guard let url = item.recording.audio else {
            error = "找不到原音文件"
            stop()
            return
        }
        let samples = item.recording.begin.samples
        decoding = Task { [weak self] in
            do {
                let wave = try await Task.detached(priority: .userInitiated) {
                    Self.wav(try OggAudio.decode(url, samples: samples))
                }.value
                guard let self, !Task.isCancelled, self.playGeneration == generation else { return }
                self.decoding = nil
                try self.startPlayer(with: wave, item: item, localOffset: safeLocal,
                                     autoPlay: autoPlay, generation: generation)
            } catch {
                guard let self, !Task.isCancelled, self.playGeneration == generation else { return }
                self.decoding = nil
                self.error = error.localizedDescription
                self.stop()
            }
        }
    }

    private func startPlayer(with wave: Data, item: TrackItem, localOffset: TimeInterval,
                             autoPlay: Bool, generation: UInt64) throws {
        if autoPlay {
            try activateAudioSession()
        }
        let newPlayer = try AVAudioPlayer(data: wave, fileTypeHint: AVFileType.wav.rawValue)
        newPlayer.enableRate = true
        newPlayer.rate = rate
        newPlayer.volume = silentTestPlayback ? 0 : 1
        newPlayer.delegate = self
        newPlayer.prepareToPlay()
        let clampedLocal = min(max(0, localOffset), max(0, newPlayer.duration - 0.005))
        newPlayer.currentTime = clampedLocal
        self.player = newPlayer

        elapsed = min(max(item.trackStart + clampedLocal, 0), duration)
        currentSample = Self.sampleOffset(for: item, localTime: clampedLocal)

        if autoPlay {
            guard newPlayer.play() else {
                throw WireError.invalid("无法播放原音")
            }
            playing = true
            startClock()
        } else {
            playing = false
            stopClock()
        }

        updateRemoteCommandsEnabled(active: true)
        updateNowPlayingInfo()
        prefetchSegment(segmentIndex + 1, generation: generation)
    }

    private func prefetchSegment(_ nextIndex: Int, generation: UInt64) {
        guard track.indices.contains(nextIndex) else { return }
        if prefetched?.index == nextIndex { return }
        prefetchTask?.cancel()
        let nextItem = track[nextIndex]
        guard let url = nextItem.recording.audio else { return }
        let samples = nextItem.recording.begin.samples
        prefetchTask = Task { [weak self] in
            do {
                let wave = try await Task.detached(priority: .userInitiated) {
                    Self.wav(try OggAudio.decode(url, samples: samples))
                }.value
                guard let self, !Task.isCancelled, self.playGeneration == generation else { return }
                self.prefetched = (index: nextIndex, data: wave)
            } catch {
                // Prefetch is best-effort; foreground loadSegment will surface any decode error if reached.
            }
        }
    }

    // MARK: - Clock Timer (Active Only While Playing)

    private func startClock() {
        stopClock()
        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickClock()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    private func stopClock() {
        clock?.invalidate()
        clock = nil
    }

    private func tickClock() {
        guard let player, track.indices.contains(segmentIndex) else {
            stopClock()
            return
        }
        let item = track[segmentIndex]
        let localTime = player.currentTime
        elapsed = min(max(item.trackStart + localTime, 0), duration)
        currentSample = Self.sampleOffset(for: item, localTime: localTime)
        if !player.isPlaying {
            playing = false
            stopClock()
            updateNowPlayingInfo()
        }
    }

    // MARK: - Audio Session, Now Playing & Remote Commands

    private func activateAudioSession(force: Bool = false) throws {
        #if os(iOS)
        guard !silentTestPlayback else { return }
        if !force && sessionActive { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        sessionActive = true
        #endif
    }

    private func updateNowPlayingInfo() {
        #if os(iOS)
        guard !silentTestPlayback, activeID != nil else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title.isEmpty ? "原音回听" : title,
            MPMediaItemPropertyArtist: "声记",
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? Double(rate) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(rate)
        ]
        if segmentCount > 1 {
            info[MPNowPlayingInfoPropertyChapterNumber] = segmentIndex + 1
            info[MPNowPlayingInfoPropertyChapterCount] = segmentCount
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        #endif
    }

    #if os(iOS)
    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        let playTarget = center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.resume() }
            return .success
        }
        let pauseTarget = center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.pause() }
            return .success
        }
        let toggleTarget = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.pauseOrResume() }
            return .success
        }

        center.skipForwardCommand.preferredIntervals = [15]
        let forwardTarget = center.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor [weak self] in self?.skip(by: interval) }
            return .success
        }

        center.skipBackwardCommand.preferredIntervals = [15]
        let backwardTarget = center.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor [weak self] in self?.skip(by: -interval) }
            return .success
        }

        let positionTarget = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let targetTime = positionEvent.positionTime
            Task { @MainActor [weak self] in self?.seek(targetTime) }
            return .success
        }

        center.changePlaybackRateCommand.supportedPlaybackRates = Self.supportedRates.map { NSNumber(value: $0) }
        let rateTarget = center.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let rateEvent = event as? MPChangePlaybackRateCommandEvent else {
                return .commandFailed
            }
            let newRate = rateEvent.playbackRate
            Task { @MainActor [weak self] in self?.setRate(newRate) }
            return .success
        }

        remoteTargets = [
            (center.playCommand, playTarget),
            (center.pauseCommand, pauseTarget),
            (center.togglePlayPauseCommand, toggleTarget),
            (center.skipForwardCommand, forwardTarget),
            (center.skipBackwardCommand, backwardTarget),
            (center.changePlaybackPositionCommand, positionTarget),
            (center.changePlaybackRateCommand, rateTarget)
        ]
        updateRemoteCommandsEnabled(active: false)
    }

    private func updateRemoteCommandsEnabled(active: Bool) {
        guard !silentTestPlayback else { return }
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = active
        center.pauseCommand.isEnabled = active
        center.togglePlayPauseCommand.isEnabled = active
        center.skipForwardCommand.isEnabled = active
        center.skipBackwardCommand.isEnabled = active
        center.changePlaybackPositionCommand.isEnabled = active
        center.changePlaybackRateCommand.isEnabled = active
    }

    private func observeAudioSession() {
        let nc = NotificationCenter.default
        let interruption = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsValue = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleInterruption(typeValue: typeValue, optionsValue: optionsValue)
            }
        }

        let routeChange = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleRouteChange(reasonValue: reasonValue)
            }
        }

        observers = [interruption, routeChange]
    }

    private func handleInterruption(typeValue: UInt?, optionsValue: UInt?) {
        guard let typeValue, let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        switch type {
        case .began:
            sessionActive = false
            if playing {
                pause()
                resumeAfterInterruption = true
            } else {
                resumeAfterInterruption = false
            }
        case .ended:
            let shouldResume = optionsValue
                .map(AVAudioSession.InterruptionOptions.init(rawValue:))?
                .contains(.shouldResume) ?? false
            let wasPlaying = resumeAfterInterruption
            resumeAfterInterruption = false
            if shouldResume && wasPlaying && activeID != nil {
                resume()
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(reasonValue: UInt?) {
        guard let reasonValue, let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }
        if reason == .oldDeviceUnavailable && playing {
            pause()
        }
    }
    #else
    private func updateRemoteCommandsEnabled(active: Bool) {}
    #endif

    // MARK: - Helpers

    private func isExactTrack(_ entries: [Recording]) -> Bool {
        guard entries.count == track.count else { return false }
        return zip(entries, track).allSatisfy { $0.id == $1.recording.id }
    }

    private func matchingSuffixIndex(for entries: [Recording]) -> Int? {
        guard let firstID = entries.first?.id,
              let idx = track.firstIndex(where: { $0.recording.id == firstID }) else { return nil }
        let suffix = track[idx...]
        guard suffix.count == entries.count else { return nil }
        return zip(entries, suffix).allSatisfy { $0.id == $1.recording.id } ? idx : nil
    }

    private func clampSeekTime(_ seconds: TimeInterval) -> TimeInterval {
        let upper = max(0, duration - 0.05)
        return min(max(0, seconds), upper)
    }

    private func locate(time: TimeInterval) -> (index: Int, localOffset: TimeInterval) {
        guard !track.isEmpty else { return (0, 0) }
        for (idx, item) in track.enumerated() {
            if time < item.trackStart + item.duration || idx == track.count - 1 {
                let local = max(0, time - item.trackStart)
                return (idx, min(local, max(0, item.duration - 0.005)))
            }
        }
        let last = track[track.count - 1]
        return (track.count - 1, max(0, last.duration - 0.005))
    }

    private static func sampleOffset(for item: TrackItem, localTime: TimeInterval) -> UInt64 {
        let delta = UInt64(max(0, localTime) * sampleRate)
        return min(item.sampleStart + delta, item.sampleEnd)
    }

    private static func normalizeRate(_ candidate: Float) -> Float {
        supportedRates.min(by: { abs($0 - candidate) < abs($1 - candidate) }) ?? 1.0
    }

    private static func defaultTitle(for date: Date) -> String {
        date.formatted(Date.VerbatimFormatStyle(
            format: "\(month: .defaultDigits)月\(day: .defaultDigits)日 · \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
            locale: Locale(identifier: "zh_CN"),
            timeZone: .current,
            calendar: .current
        ))
    }

    private nonisolated static func wav(_ samples: [Int16]) -> Data {
        var data = Data("RIFF".utf8)
        let length = UInt32(samples.count * 2)
        func append<T: FixedWidthInteger>(_ number: T) {
            var little = number.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        append(length + 36)
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(16_000))
        append(UInt32(32_000))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(length)
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
