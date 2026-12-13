import BackgroundTasks
import Foundation
import OSLog
import PassportCore
import SherpaOnnx
import SwiftUI

enum TranscriptionLanguage: String, CaseIterable, Identifiable {
    case auto = "auto"
    case zh = "zh"
    case en = "en"
    case yue = "yue"
    case ja = "ja"
    case ko = "ko"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "自动识别（推荐）"
        case .zh: return "中文普通话"
        case .en: return "English"
        case .yue: return "粤语"
        case .ja: return "日本語"
        case .ko: return "한국어"
        }
    }

    var shortLabel: String {
        switch self {
        case .auto: return "自动"
        case .zh: return "中文"
        case .en: return "EN"
        case .yue: return "粤语"
        case .ja: return "日语"
        case .ko: return "韩语"
        }
    }
}

struct TranscriptParagraph: Codable, Identifiable, Equatable, Sendable {
    let session: String
    let date: Date
    let startSample: UInt64
    let endSample: UInt64
    var text: String
    var emotion: String?
    var event: String?
    var bookmarked: Bool?
    var edited: Bool?

    var id: String { "\(session)/\(startSample)" }
    var isBookmarked: Bool { bookmarked == true }

    var displayTag: String? {
        if let event = event, !event.isEmpty {
            switch event.uppercased() {
            case "LAUGHTER": return "笑声"
            case "APPLAUSE": return "掌声"
            case "BGM": return "背景音乐"
            case "CRY": return "哭声"
            case "SNEEZE": return "喷嚏"
            case "COUGH": return "咳嗽"
            default: break
            }
        }
        if let emotion = emotion, !emotion.isEmpty {
            switch emotion.uppercased() {
            case "HAPPY": return "愉悦"
            case "SAD": return "低落"
            case "ANGRY": return "激动"
            case "SURPRISED": return "惊讶"
            default: break
            }
        }
        return nil
    }
}

private struct TranscriptBatch: Codable, Sendable {
    let fingerprint: String
    var paragraphs: [TranscriptParagraph]
}

private struct AudioPiece: Sendable {
    let url: URL
    let offset: UInt64
    let samples: UInt32
    let date: Date
    let received: Date
    let checkpoint: TranscriptionPlan.Piece
}

@MainActor
final class JournalTranscription: ObservableObject {
    static let backgroundIdentifier = "com.folotoy.aipassport.ios.transcription"
    private nonisolated static let logger = Logger(subsystem: "com.folotoy.aipassport.ios", category: "Transcription")

    @Published private var batches: [String: TranscriptBatch] = [:]
    @Published private(set) var running = false
    @Published private(set) var status: String?
    @Published private(set) var progressCompleted = 0
    @Published private(set) var progressTotal = 0
    @Published private(set) var revision = 0
    @Published var automatic = UserDefaults.standard.object(forKey: "passport.autoTranscription") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(automatic, forKey: "passport.autoTranscription")
            planAutomatic()
        }
    }
    @Published var language: TranscriptionLanguage = TranscriptionLanguage(
        rawValue: UserDefaults.standard.string(forKey: "passport.transcriptionLanguage") ?? ""
    ) ?? .auto {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: "passport.transcriptionLanguage")
            Task { await engine.releaseModels() }
        }
    }

    private var cachedAll: [TranscriptParagraph] = []
    private var cachedByHour: [Date: [TranscriptParagraph]] = [:]
    private var snapshots: [RecordingSession] = []
    private var snapshotRevision = 0
    private var foreground = false
    private var scheduled: Task<Void, Never>?
    private var foregroundWork: Task<Void, Never>?
    private var backgroundDue: Date?
    private var retryAfter: [String: Date] = [:]
    private var libraryReadable = true
    private let engine = SenseVoiceEngine()

    private var libraryURL: URL {
        URL.applicationSupportDirectory.appendingPathComponent("AI Passport", isDirectory: true)
            .appendingPathComponent("Transcripts.json")
    }

    init() {
        loadSavedTranscripts()
    }

    private func rebuildCache() {
        let sorted = batches.values.flatMap(\.paragraphs).sorted { $0.date < $1.date }
        cachedAll = sorted
        let calendar = Calendar.current
        cachedByHour = Dictionary(grouping: sorted) { paragraph in
            calendar.dateInterval(of: .hour, for: paragraph.date)?.start ?? paragraph.date
        }
    }

    private func loadSavedTranscripts() {
        guard FileManager.default.fileExists(atPath: libraryURL.path) else { return }
        do {
            batches = try JSONDecoder().decode([String: TranscriptBatch].self, from: Data(contentsOf: libraryURL))
            rebuildCache()
            libraryReadable = true
            status = nil
        } catch {
            libraryReadable = false
            status = "已有转录暂时无法读取：\(error.localizedDescription)"
        }
    }

    var all: [TranscriptParagraph] { cachedAll }

    func paragraphs(hour: Date) -> [TranscriptParagraph] {
        let normalized = Calendar.current.dateInterval(of: .hour, for: hour)?.start ?? hour
        return cachedByHour[normalized] ?? []
    }

    func updateParagraphText(id: String, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var updated = batches
        for (sessionKey, var batch) in updated {
            if let index = batch.paragraphs.firstIndex(where: { $0.id == id }) {
                batch.paragraphs[index].text = trimmed
                batch.paragraphs[index].edited = true
                updated[sessionKey] = batch
                persistBatchesAsync(updated)
                return
            }
        }
    }

    func toggleBookmark(paragraphID: String) {
        var updated = batches
        for (sessionKey, var batch) in updated {
            if let index = batch.paragraphs.firstIndex(where: { $0.id == paragraphID }) {
                batch.paragraphs[index].bookmarked = !(batch.paragraphs[index].bookmarked ?? false)
                updated[sessionKey] = batch
                persistBatchesAsync(updated)
                return
            }
        }
    }

    func removeSession(_ sessionID: String) {
        guard batches[sessionID] != nil else { return }
        var updated = batches
        updated.removeValue(forKey: sessionID)
        retryAfter.removeValue(forKey: sessionID)
        persistBatchesAsync(updated)
    }

    func removeDeviceSessions(devicePrefix: String) {
        let keys = batches.keys.filter { $0.hasPrefix(devicePrefix + "/") }
        guard !keys.isEmpty else { return }
        var updated = batches
        for key in keys {
            updated.removeValue(forKey: key)
            retryAfter.removeValue(forKey: key)
        }
        persistBatchesAsync(updated)
    }

    func retranscribe(sessionID: String, sessions: [RecordingSession]) {
        guard !running else { return }
        var updated = batches
        updated.removeValue(forKey: sessionID)
        retryAfter.removeValue(forKey: sessionID)
        batches = updated
        rebuildCache()
        revision += 1
        let target = sessions.filter { $0.id == sessionID }
        if !target.isEmpty { start(target) }
    }

    private func persistBatchesAsync(_ updated: [String: TranscriptBatch]) {
        batches = updated
        rebuildCache()
        revision += 1
        let url = libraryURL
        Task.detached(priority: .utility) {
            do {
                let data = try JSONEncoder().encode(updated)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                Self.logger.error("Failed to save transcripts: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func setForeground(_ active: Bool) {
        foreground = active
        if !active { foregroundWork?.cancel() }
        if active, !libraryReadable { loadSavedTranscripts() }
        planAutomatic()
    }

    func recordingsChanged(_ sessions: [RecordingSession]) {
        snapshots = sessions
        snapshotRevision += 1
        planAutomatic()
    }

    private struct Job {
        let session: String
        let pieces: [AudioPiece]
        let range: Range<Int>
        let due: Date
    }

    private func jobs(for sessions: [RecordingSession], manual: Bool) -> [Job] {
        sessions.compactMap { session in
            let pieces = session.entries.compactMap { entry -> AudioPiece? in
                guard let row = entry.recording, let url = row.audio,
                      FileManager.default.fileExists(atPath: url.path) else { return nil }
                let begin = row.begin
                return AudioPiece(url: url, offset: begin.offset, samples: begin.samples, date: entry.date,
                                  received: row.received, checkpoint: .init(item: begin.item, crc: begin.crc,
                                                                           samples: begin.samples))
            }
            guard !pieces.isEmpty else { return nil }
            let keys = pieces.map(\.checkpoint)
            let saved = batches[session.id]?.fingerprint
            let retry = manual ? Date.distantPast : retryAfter[session.id] ?? .distantPast
            if !manual, !session.ended, let range = TranscriptionPlan.next(keys, saved: saved, flushTail: false) {
                return Job(session: session.id, pieces: pieces, range: range, due: retry)
            }
            guard let range = TranscriptionPlan.next(keys, saved: saved, flushTail: true) else { return nil }
            let quiet = (pieces.map(\.received).max() ?? .distantPast).addingTimeInterval(12)
            let due = manual || session.ended ? retry : max(retry, quiet)
            return Job(session: session.id, pieces: pieces, range: range, due: due)
        }
    }

    private func planAutomatic() {
        scheduled?.cancel()
        scheduled = nil
        guard automatic, libraryReadable else {
            cancelBackground()
            return
        }
        guard !running else { return }

        guard let due = jobs(for: snapshots, manual: false).map(\.due).min() else {
            cancelBackground()
            return
        }
        if foreground {
            cancelBackground()
            let delay = max(0.15, due.timeIntervalSinceNow)
            scheduled = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, self.foreground, self.automatic else { return }
                self.startForeground()
            }
        } else {
            scheduleBackground(due: due)
        }
    }

    private func scheduleBackground(due: Date) {
        let earliest = max(due, Date())
        if let backgroundDue, earliest >= backgroundDue { return }
        let request = BGProcessingTaskRequest(identifier: Self.backgroundIdentifier)
        request.earliestBeginDate = earliest
        do {
            try BGTaskScheduler.shared.submit(request)
            backgroundDue = earliest
        } catch {
            Self.logger.debug("Unable to schedule background transcription: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func cancelBackground() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundIdentifier)
        backgroundDue = nil
    }

    func processInBackground(load: () async throws -> [RecordingSession]) async -> Bool {
        backgroundDue = nil
        guard automatic, !foreground, !running else { return true }
        let revision = snapshotRevision
        do {
            let sessions = try await load()
            try Task.checkCancellation()
            if snapshotRevision == revision { snapshots = sessions }
            guard automatic, !foreground, !running else { return true }
            return await run()
        } catch {
            if automatic, !foreground { scheduleBackground(due: Date().addingTimeInterval(120)) }
            return false
        }
    }

    func start(_ sessions: [RecordingSession]) {
        guard !running, foregroundWork == nil, libraryReadable else { return }
        guard !jobs(for: sessions, manual: true).isEmpty else {
            status = sessions.isEmpty ? "暂无已同步原音" : "已同步的原音已完成离线转写"
            return
        }
        startForeground(manual: sessions)
    }

    private func startForeground(manual: [RecordingSession]? = nil) {
        guard foregroundWork == nil, !running else { return }
        scheduled?.cancel()
        scheduled = nil
        foregroundWork = Task { [weak self] in
            guard let self else { return }
            _ = await self.run(manual: manual)
            self.foregroundWork = nil
            self.planAutomatic()
        }
    }

    private func run(manual: [RecordingSession]? = nil) async -> Bool {
        guard !running, libraryReadable else { return false }
        running = true
        progressCompleted = 0
        let initialJobs = jobs(for: manual ?? snapshots, manual: manual != nil).filter { $0.due <= Date() }
        progressTotal = max(1, initialJobs.count)
        var saved = false
        var failed = false
        let selectedLang = language.rawValue
        let url = libraryURL
        defer {
            running = false
            progressCompleted = 0
            progressTotal = 0
            if saved { revision += 1 }
            if !failed { status = saved ? "离线转写已保存" : nil }
            planAutomatic()
        }

        while !Task.isCancelled, manual != nil || automatic,
              let job = jobs(for: manual ?? snapshots, manual: manual != nil).first(where: { $0.due <= Date() }) {
            status = progressTotal > 1
                ? "正在离线转写（\(progressCompleted + 1)/\(progressTotal)）"
                : "正在离线转写"
            do {
                let paragraphs = try await engine.recognize(session: job.session,
                                                            pieces: Array(job.pieces[job.range]),
                                                            language: selectedLang)
                try Task.checkCancellation()
                let cutoff = job.pieces[job.range.lowerBound].offset
                let existingBatch = batches[job.session]
                let prior = existingBatch?.paragraphs.filter { $0.endSample <= cutoff } ?? []
                // Preserve user bookmarks / edits on unchanged IDs if re-running overlap
                let priorMeta = Dictionary(uniqueKeysWithValues: (existingBatch?.paragraphs ?? []).map { ($0.id, $0) })
                let mergedNew = paragraphs.map { item -> TranscriptParagraph in
                    var next = item
                    if let old = priorMeta[item.id] {
                        if old.isBookmarked { next.bookmarked = true }
                    }
                    return next
                }
                let fingerprint = job.pieces[..<job.range.upperBound].map(\.checkpoint.key).joined(separator: ",")
                var updated = batches
                updated[job.session] = TranscriptBatch(fingerprint: fingerprint, paragraphs: prior + mergedNew)
                try await Task.detached(priority: .utility) {
                    let data = try JSONEncoder().encode(updated)
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                }.value
                batches = updated
                rebuildCache()
                retryAfter[job.session] = nil
                progressCompleted += 1
                saved = true
            } catch is CancellationError {
                break
            } catch {
                retryAfter[job.session] = Date().addingTimeInterval(120)
                status = "转写失败，稍后自动重试：\(error.localizedDescription)"
                failed = true
                if manual != nil { break }
            }
        }
        await engine.releaseModels()
        return !Task.isCancelled && !failed
    }
}

private actor SenseVoiceEngine {
    private typealias Models = (SherpaOnnxOfflineRecognizer, SherpaOnnxVoiceActivityDetectorWrapper, String)
    private var models: Models?

    func releaseModels() { models = nil }

    private func loadModels(language: String) throws -> Models {
        if let models, models.2 == language { return models }
        guard let model = Bundle.main.url(forResource: "model.int8", withExtension: "onnx", subdirectory: "models/sensevoice"),
              let tokens = Bundle.main.url(forResource: "tokens", withExtension: "txt", subdirectory: "models/sensevoice"),
              let vad = Bundle.main.url(forResource: "silero_vad", withExtension: "onnx", subdirectory: "models/vad") else {
            throw WireError.invalid("内置 SenseVoice 模型文件缺失")
        }
        let senseVoice = sherpaOnnxOfflineSenseVoiceModelConfig(model: model.path, language: language,
                                                               useInverseTextNormalization: true)
        let config = sherpaOnnxOfflineModelConfig(tokens: tokens.path, numThreads: 2, provider: "cpu",
                                                   modelType: "sense_voice", senseVoice: senseVoice)
        var recognizerConfig = sherpaOnnxOfflineRecognizerConfig(featConfig: sherpaOnnxFeatureConfig(), modelConfig: config)
        let recognizer = SherpaOnnxOfflineRecognizer(config: &recognizerConfig)
        var vadConfig = sherpaOnnxVadModelConfig(sileroVad: sherpaOnnxSileroVadModelConfig(model: vad.path,
                                                                                          minSilenceDuration: 0.45,
                                                                                          minSpeechDuration: 0.25,
                                                                                          maxSpeechDuration: 18))
        let detector = SherpaOnnxVoiceActivityDetectorWrapper(config: &vadConfig, buffer_size_in_seconds: 48)
        let loaded: Models = (recognizer, detector, language)
        self.models = loaded
        return loaded
    }

    private static func extractMetadata(from rawText: String) -> (clean: String, emotion: String?, event: String?) {
        var emotion: String?
        var event: String?
        let knownEmotions: Set<String> = ["HAPPY", "SAD", "ANGRY", "NEUTRAL", "FEARFUL", "DISGUSTED", "SURPRISED"]
        let knownEvents: Set<String> = ["BGM", "APPLAUSE", "LAUGHTER", "CRY", "SNEEZE", "COUGH", "BREATH"]

        if let regex = try? NSRegularExpression(pattern: "<\\|([^|>]+)\\|>") {
            let nsRange = NSRange(rawText.startIndex..<rawText.endIndex, in: rawText)
            for match in regex.matches(in: rawText, range: nsRange) {
                if let tagRange = Range(match.range(at: 1), in: rawText) {
                    let tag = String(rawText[tagRange]).uppercased()
                    if knownEmotions.contains(tag), tag != "NEUTRAL" { emotion = tag }
                    if knownEvents.contains(tag) { event = tag }
                }
            }
        }
        let clean = rawText
            .replacingOccurrences(of: "<\\|[^>]*\\|>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (clean, emotion, event)
    }

    func recognize(session: String, pieces: [AudioPiece], language: String) throws -> [TranscriptParagraph] {
        try Task.checkCancellation()
        let (recognizer, detector, _) = try loadModels(language: language)
        var paragraphs: [TranscriptParagraph] = []
        var samples: [Float] = []
        var anchor: AudioPiece?

        func flush() throws {
            try Task.checkCancellation()
            guard let anchor, !samples.isEmpty else { return }
            detector.reset()
            for start in stride(from: 0, to: samples.count, by: 512) {
                detector.acceptWaveform(samples: Array(samples[start..<min(start + 512, samples.count)]))
            }
            detector.flush()
            while !detector.isEmpty() {
                try Task.checkCancellation()
                let span = detector.front()
                detector.pop()
                let start = max(0, span.start)
                let end = min(samples.count, start + span.n)
                guard start < end else { continue }
                let recognized = recognizer.decode(samples: Array(samples[start..<end]))
                let parsed = Self.extractMetadata(from: recognized.text)
                guard !parsed.clean.isEmpty else { continue }
                let paragraph = TranscriptParagraph(
                    session: session,
                    date: anchor.date.addingTimeInterval(Double(start) / 16_000),
                    startSample: anchor.offset + UInt64(start),
                    endSample: anchor.offset + UInt64(end),
                    text: parsed.clean,
                    emotion: parsed.emotion,
                    event: parsed.event
                )
                if let last = paragraphs.last, paragraph.startSample >= last.endSample,
                   paragraph.startSample - last.endSample < 9_600,
                   paragraph.text.count + last.text.count <= 110 {
                    paragraphs.removeLast()
                    let separator = "。？！.!?，,".contains(last.text.last ?? "。") ? "" : "，"
                    paragraphs.append(TranscriptParagraph(
                        session: session,
                        date: last.date,
                        startSample: last.startSample,
                        endSample: paragraph.endSample,
                        text: last.text + separator + paragraph.text,
                        emotion: last.emotion ?? paragraph.emotion,
                        event: last.event ?? paragraph.event
                    ))
                } else {
                    paragraphs.append(paragraph)
                }
            }
            samples.removeAll(keepingCapacity: true)
        }

        for piece in pieces {
            try Task.checkCancellation()
            if let anchor, piece.offset != anchor.offset + UInt64(samples.count) || samples.count >= 30 * 16_000 {
                try flush()
            }
            if samples.isEmpty { anchor = piece }
            let pcm = try OggAudio.decode(piece.url, samples: piece.samples)
            samples.append(contentsOf: pcm.lazy.map { Float($0) / 32_768 })
        }
        try flush()
        return paragraphs
    }
}

struct TranscriptionSettings: View {
    @ObservedObject var model: AppModel
    @ObservedObject var transcripts: JournalTranscription

    var body: some View {
        JournalScroll {
            JournalPageHeader(title: "转录模型", eyebrow: "PASSPORT · 本地转写")
            JournalCard {
                VStack(alignment: .leading, spacing: 10) {
                    Label("本地高效 · 离线运行", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.journalGold)
                    Text("SenseVoice Small INT8").font(.title3.weight(.semibold))
                    Text("内置多语言离线语音识别与 Silero VAD 端点检测，飞行模式亦可完整转录，并自动保留语境情绪与环境声音标签。")
                        .font(.subheadline).foregroundStyle(Color.journalMuted).lineSpacing(3)
                }
            }
            JournalCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("识别语言").font(.subheadline.weight(.medium))
                        Spacer()
                        Picker("识别语言", selection: $transcripts.language) {
                            ForEach(TranscriptionLanguage.allCases) { lang in
                                Text(lang.label).tag(lang)
                            }
                        }
                        .pickerStyle(.menu)
                        .tint(Color.journalGold)
                    }
                    Text("“自动识别”支持中英混说、粤语、日韩语自动切换；单语种环境下可手动锁定以提升专有名词准确度。")
                        .font(.caption).foregroundStyle(Color.journalMuted)
                }
            }
            JournalCard {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("自动转录", isOn: $transcripts.automatic)
                    Text("录音同步后静默 12 秒或每满 15 分钟自动排队转写，停录后自动补齐尾段。")
                        .font(.caption).foregroundStyle(Color.journalMuted)
                    Text("锁屏时由 iOS 安排后台转录，打开声记会自动补转。")
                        .font(.caption).foregroundStyle(Color.journalMuted)
                }
            }
            if transcripts.running {
                JournalCard {
                    HStack(spacing: 10) {
                        ProgressView().tint(Color.journalGold)
                        Text(transcripts.status ?? "正在离线转写")
                            .font(.subheadline).foregroundStyle(Color.journalMuted)
                    }
                }
            } else {
                JournalButton(label: "立即转写已同步录音", primary: true) { transcripts.start(model.sessions) }
            }
            if let status = transcripts.status, !transcripts.running {
                Text(status).font(.caption).foregroundStyle(Color.journalMuted)
            }
        }
    }
}
