import BackgroundTasks
import Combine
import PassportCore
import SwiftUI
import UIKit

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var syncState = SyncState()
    @Published private(set) var sessions: [RecordingSession] = []
    @Published private(set) var hours: [JournalHourData] = []
    @Published private(set) var hoursByDay: [Date: [JournalHourData]] = [:]
    private(set) var sync: BluetoothSync!

    init() {
        #if DEBUG
        let devicePreview = ProcessInfo.processInfo.environment["PASSPORT_UI_TEST_DEVICE_STATUS"]
        if devicePreview == "connected" || devicePreview == "recording" {
            syncState.connected = true
            syncState.message = "已连接，接收录音中"
            let flags: UInt8 = devicePreview == "recording" ? 1 : 0
            if case let .status(status) = try? Notice.parse(Data([0x13, flags, 82, 0, 0, 0, 0])) {
                syncState.status = status
            }
        }
        #endif
        sync = BluetoothSync(onState: { [weak self] in
            #if DEBUG
            if devicePreview == "connected" || devicePreview == "recording" { return }
            #endif
            self?.syncState = $0
        }, onRecordings: { [weak self] rows in
            guard let self else { return }
            let built = RecordingSession.build(rows)
            let builtHours = JournalHourData.build(built)
            let grouped = Dictionary(grouping: builtHours) { Calendar.current.startOfDay(for: $0.date) }
            self.sessions = built
            self.hours = builtHours
            self.hoursByDay = grouped
        })
    }
}

enum JournalTab: String, CaseIterable {
    case timeline = "时光", chat = "对话", search = "搜索"
    var icon: String {
        switch self {
        case .timeline: return "clock"
        case .chat: return "bubble.left"
        case .search: return "magnifyingglass"
        }
    }
}

enum JournalRoute: Hashable {
    case device, settings, diagnostics, about, storage, transcription, ai, hour(Date)
}

@MainActor
final class PassportAppDelegate: UIResponder, UIApplicationDelegate {
    let model = AppModel()
    let transcripts = JournalTranscription()
    let ai = JournalAI()
    lazy var phoneRecorder = PhoneRecorder(sync: model.sync)
    let privacyLock = PrivacyLock()
    private var recordingsObservation: AnyCancellable?
    private var transcriptionObservation: AnyCancellable?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: JournalTranscription.backgroundIdentifier,
                                        using: .main) { [weak self] task in
            let operation = Task { @MainActor in
                guard let self else {
                    task.setTaskCompleted(success: false)
                    return
                }
                let success = await self.transcripts.processInBackground {
                    try await self.model.sync.recordingSessions()
                }
                task.setTaskCompleted(success: success)
            }
            task.expirationHandler = { operation.cancel() }
        }
        recordingsObservation = model.$sessions.sink { [weak transcripts] in
            transcripts?.recordingsChanged($0)
        }
        transcriptionObservation = transcripts.$revision.dropFirst().sink { [weak transcripts, weak ai] _ in
            guard let transcripts else { return }
            ai?.planInsights(transcripts.all)
        }
        return true
    }
}

@main
struct PassportApp: App {
    @AppStorage("passport.appearance") private var appearance: JournalAppearance = .system
    @UIApplicationDelegateAdaptor(PassportAppDelegate.self) private var appDelegate
    @StateObject private var playback = Playback()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        let model = appDelegate.model
        let transcripts = appDelegate.transcripts
        let ai = appDelegate.ai
        let phoneRecorder = appDelegate.phoneRecorder
        let privacyLock = appDelegate.privacyLock

        WindowGroup {
            ZStack {
                JournalRoot(model: model, playback: playback, transcripts: transcripts, ai: ai,
                            phoneRecorder: phoneRecorder, privacyLock: privacyLock, appearance: $appearance)
                    .privacyBlur(active: scenePhase != .active && privacyLock.enabled && !privacyLock.isLocked)

                if privacyLock.isLocked {
                    PrivacyShieldView(lock: privacyLock)
                        .transition(.opacity)
                        .zIndex(100)
                }
            }
            .preferredColorScheme(appearance.scheme)
            .tint(.journalGold)
            .onAppear {
                transcripts.setForeground(scenePhase == .active)
                ai.setForeground(scenePhase == .active)
                ai.planInsights(transcripts.all)
            }
            .onChange(of: scenePhase) { _, phase in
                let active = phase == .active
                model.sync.noteScene(String(describing: phase))
                transcripts.setForeground(active)
                ai.setForeground(active)
                if active {
                    model.sync.refresh()
                } else if phase == .background {
                    privacyLock.lockIfNeeded()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                model.sync.resyncTime()
            }
        }
    }
}

private struct JournalRoot: View {
    @ObservedObject var model: AppModel
    @ObservedObject var playback: Playback
    @ObservedObject var transcripts: JournalTranscription
    @ObservedObject var ai: JournalAI
    @ObservedObject var phoneRecorder: PhoneRecorder
    @ObservedObject var privacyLock: PrivacyLock
    @Binding var appearance: JournalAppearance
    @State private var tab: JournalTab = .timeline
    @State private var selectedDay = Calendar.current.startOfDay(for: Date())
    @State private var timelineRoutes: [JournalRoute] = []
    @State private var chatRoutes: [JournalRoute] = []
    @State private var searchRoutes: [JournalRoute] = []
    @State private var showPlayer = false
    @State private var playerDetent: PresentationDetent = .medium
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        tabs
            .foregroundStyle(Color.journalPaper)
            .sheet(isPresented: $showPlayer) {
                JournalPlayerSheet(playback: playback, transcripts: transcripts,
                                   detent: $playerDetent, close: { showPlayer = false })
                    .presentationDetents([.medium, .large], selection: $playerDetent)
                    .presentationDragIndicator(.visible)
                    .presentationBackground(.clear)
                    .presentationCornerRadius(34)
            }
    }

    @ViewBuilder private var tabs: some View {
        if #available(iOS 18, *) {
            TabView(selection: $tab) {
                ForEach(JournalTab.allCases, id: \.self) { item in
                    Tab(item.rawValue, systemImage: item.icon, value: item, role: item == .search ? .search : nil) {
                        page(for: item)
                    }
                }
            }
        } else {
            TabView(selection: $tab) {
                ForEach(JournalTab.allCases, id: \.self) { item in
                    page(for: item)
                        .tabItem { Label(item.rawValue, systemImage: item.icon) }
                        .tag(item)
                }
            }
        }
    }

    @ViewBuilder private func page(for item: JournalTab) -> some View {
        switch item {
        case .timeline:
            navigation(path: $timelineRoutes) { navigate in
                JournalTimeline(model: model, transcripts: transcripts, playback: playback, ai: ai,
                                phoneRecorder: phoneRecorder, navigate: navigate, selected: $selectedDay)
            }
        case .chat:
            navigation(path: $chatRoutes) { navigate in
                JournalChat(model: model, transcripts: transcripts, playback: playback, ai: ai, navigate: navigate)
            }
        case .search:
            navigation(path: $searchRoutes) { navigate in
                JournalSearch(model: model, transcripts: transcripts, playback: playback, ai: ai, navigate: navigate,
                              openChat: { tab = .chat })
            }
        }
    }

    private func navigation<Content: View>(
        path: Binding<[JournalRoute]>,
        @ViewBuilder content: (_ navigate: @escaping (JournalRoute) -> Void) -> Content
    ) -> some View {
        let navigate: (JournalRoute) -> Void = { path.wrappedValue.append($0) }
        return NavigationStack(path: path) {
            pageBackground(suppressMiniPlayerForHour: nil) { content(navigate) }
                .navigationDestination(for: JournalRoute.self) { route in
                    let hourDate: Date? = {
                        if case let .hour(date) = route { return date }
                        return nil
                    }()
                    pageBackground(suppressMiniPlayerForHour: hourDate) {
                        switch route {
                        case .device: JournalDevice(model: model, navigate: navigate)
                        case .settings:
                            JournalSettings(appearance: $appearance, model: model, transcripts: transcripts,
                                            ai: ai, privacyLock: privacyLock, navigate: navigate)
                        case .diagnostics: JournalDiagnostics(model: model)
                        case .about: JournalAbout()
                        case .storage: JournalStorage(model: model, transcripts: transcripts)
                        case .transcription: TranscriptionSettings(model: model, transcripts: transcripts)
                        case .ai: JournalAISettings(ai: ai)
                        case let .hour(date):
                            JournalHour(date: date, model: model, playback: playback, transcripts: transcripts, ai: ai,
                                        openPlayer: { showPlayer = true }, openChat: { tab = .chat })
                        }
                    }
                    .journalSwipeBack()
                    .toolbar(.hidden, for: .tabBar)
                }
        }
    }

    private func pageBackground<Content: View>(
        suppressMiniPlayerForHour hourDate: Date?,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let hideMiniPlayer: Bool = {
            guard let hourDate, playback.activeID != nil, let current = playback.currentDate else { return false }
            return Calendar.current.isDate(current, equalTo: hourDate, toGranularity: .hour)
        }()

        return ZStack {
            JournalBackground()
            content()
        }
        .safeAreaInset(edge: .bottom, spacing: 6) {
            VStack(spacing: 8) {
                if phoneRecorder.recording {
                    phoneRecordingBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if !hideMiniPlayer {
                    miniPlayer
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .animation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0.04),
                       value: playback.activeID != nil)
            .animation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0.04),
                       value: phoneRecorder.recording)
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private var phoneRecordingBar: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        return HStack(spacing: 12) {
            HStack(spacing: 3) {
                ForEach(0..<4, id: \.self) { index in
                    let factor = [0.65, 1.0, 0.85, 0.55][index]
                    let level = max(0.18, Double(phoneRecorder.audioLevel) * factor)
                    Capsule()
                        .fill(Color.journalDanger)
                        .frame(width: 3, height: 6 + 16 * level)
                }
            }
            .frame(width: 24, height: 24)
            .animation(.easeOut(duration: 0.08), value: phoneRecorder.audioLevel)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("iPhone 录音中")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.journalOnDeep)
                    if phoneRecorder.markers > 0 {
                        Text("· \(phoneRecorder.markers) 标记")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.journalGoldLight)
                    }
                }
                Text(journalClock(phoneRecorder.elapsed))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.journalOnDeepMuted)
            }
            Spacer(minLength: 4)
            Button {
                phoneRecorder.addMarker()
            } label: {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.journalGoldLight)
                    .frame(width: 36, height: 36)
                    .background(Color.journalGoldLight.opacity(0.16), in: Circle())
            }
            .buttonStyle(JournalPressStyle(pressedScale: 0.88, pressedOpacity: 0.8))
            .accessibilityLabel("添加标记")

            Button {
                Task { await phoneRecorder.stop() }
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color.white)
                    .frame(width: 36, height: 36)
                    .background(Color.journalDanger, in: Circle())
            }
            .buttonStyle(JournalPressStyle(pressedScale: 0.88, pressedOpacity: 0.8))
            .accessibilityLabel("停止本机录音")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(LinearGradient(colors: [Color.journalDeepRaised, Color.journalDeep],
                                   startPoint: .topLeading, endPoint: .bottomTrailing), in: shape)
        .overlay(shape.strokeBorder(Color.journalDanger.opacity(0.42), lineWidth: 0.9))
        .shadow(color: Color.journalShadow.opacity(0.22), radius: 16, y: 8)
        .sensoryFeedback(.impact(weight: .medium), trigger: phoneRecorder.markers)
    }

    @ViewBuilder private var miniPlayer: some View {
        if playback.activeID != nil {
            let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
            let progress = playback.progress
            HStack(spacing: 10) {
                Button { playback.pauseOrResume() } label: {
                    ZStack {
                        Circle().fill(LinearGradient(colors: [Color.journalGoldFillLight, Color.journalGoldFill],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                        Image(systemName: playback.playing ? "pause.fill" : "play.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(Color.journalOnGold)
                            .offset(x: playback.playing ? 0 : 1)
                    }
                    .frame(width: 40, height: 40)
                }
                .buttonStyle(JournalPressStyle(pressedScale: 0.88, pressedOpacity: 0.8))
                .accessibilityIdentifier("mini-player-play")
                .accessibilityLabel("播放或暂停")
                .accessibilityValue(playback.playing ? "正在播放" : "已暂停")

                Button { showPlayer = true } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(playback.title.isEmpty ? "原音回听" : playback.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.journalPaper)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if playback.rate != 1.0 {
                                    Text(formatPlaybackRate(playback.rate))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color.journalGold)
                                }
                            }
                            GeometryReader { proxy in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.journalLine.opacity(0.7))
                                    Capsule()
                                        .fill(LinearGradient(colors: [Color.journalGoldFillLight, Color.journalGoldFill],
                                                             startPoint: .leading, endPoint: .trailing))
                                        .frame(width: max(2, proxy.size.width * progress))
                                }
                            }
                            .frame(height: 2.5)
                            HStack(spacing: 5) {
                                Text(playback.currentDate.map { journalDate($0, "clock") } ?? "")
                                    .monospacedDigit()
                                Spacer(minLength: 4)
                                Text("\(journalClock(playback.elapsed)) / \(journalClock(playback.duration))")
                                    .monospacedDigit()
                            }
                            .font(.caption2)
                            .foregroundStyle(Color.journalMuted)
                        }
                        Image(systemName: "chevron.up")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.journalGold)
                            .frame(width: 26, height: 26)
                            .background(Color.journalGold.opacity(0.1), in: Circle())
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("mini-player-expand")
                .accessibilityLabel("展开播放器")

                Button { playback.stop() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.journalMuted)
                        .frame(width: 28, height: 28)
                        .background(Color.journalRaised.opacity(0.7), in: Circle())
                }
                .buttonStyle(JournalPressStyle(pressedScale: 0.88, pressedOpacity: 0.75))
                .accessibilityIdentifier("mini-player-stop")
                .accessibilityLabel("结束播放")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: shape)
            .overlay(shape.strokeBorder(Color.journalLine.opacity(0.65), lineWidth: 0.75))
            .shadow(color: Color.journalShadow.opacity(0.16), radius: 16, y: 8)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .sensoryFeedback(.impact(weight: .light), trigger: playback.playing)
        }
    }
}

func formatPlaybackRate(_ rate: Float) -> String {
    if abs(rate - Float(Int(rate))) < 0.01 {
        return "\(Int(rate)).0×"
    }
    return String(format: "%.3g×", rate)
}

private struct JournalPlayerSheet: View {
    @ObservedObject var playback: Playback
    @ObservedObject var transcripts: JournalTranscription
    @Binding var detent: PresentationDetent
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var compact: Bool { detent == .medium }
    private var canControl: Bool { playback.activeID != nil && playback.duration > 0 }

    private var statusText: String {
        guard playback.activeID != nil else { return "回听已结束" }
        if playback.duration == 0 { return "正在准备原音" }
        return playback.playing ? "正在播放" : "已暂停"
    }

    private var title: String {
        if !playback.title.isEmpty { return playback.title }
        return playback.currentDate.map { journalDate($0, "weekday") } ?? "原音回听"
    }

    private var subtitle: String {
        guard let date = playback.currentDate else { return "选择一个片段，继续回听" }
        return journalDate(date, "weekday") + " · " + journalDate(date, "clock")
    }

    private var activeSubtitleLine: String? {
        guard let sessionID = playback.activeSessionID else { return nil }
        let sample = playback.currentSample
        return transcripts.all.first { p in
            p.session == sessionID && sample >= p.startSample && sample < p.endSample
        }?.text
    }

    var body: some View {
        ZStack {
            JournalBackground()
            RadialGradient(colors: [Color.journalGold.opacity(0.08), .clear],
                           center: .top, startRadius: 0, endRadius: 360)
                .ignoresSafeArea()
            ScrollView {
                VStack(spacing: compact ? 8 : 18) {
                    header
                    JournalPlaybackDial(progress: playback.progress, playing: playback.playing,
                                        compact: compact, reduceMotion: reduceMotion)
                        .frame(maxWidth: .infinity)
                    VStack(spacing: 2) {
                        Text(title)
                            .font(.system(compact ? .headline : .title2, design: .serif, weight: .semibold))
                            .multilineTextAlignment(.center)
                        Text(subtitle)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.journalMuted)
                    }
                    .frame(maxWidth: .infinity)

                    if let caption = activeSubtitleLine {
                        Text("“\(caption)”")
                            .font(compact ? .caption : .subheadline)
                            .foregroundStyle(Color.journalPaper.opacity(0.9))
                            .multilineTextAlignment(.center)
                            .lineLimit(compact ? 1 : 4)
                            .lineSpacing(3)
                            .padding(.horizontal, 12)
                            .padding(.vertical, compact ? 6 : 10)
                            .frame(maxWidth: .infinity)
                            .background(Color.journalCard.opacity(0.8), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.journalLine.opacity(0.6), lineWidth: 0.75))
                            .animation(.easeInOut(duration: 0.2), value: caption)
                    }

                    JournalScrubber(elapsed: playback.elapsed, duration: playback.duration,
                                    enabled: canControl) { playback.seek($0) }
                    controls
                    speedBar
                    if let error = playback.error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.journalDanger)
                            .multilineTextAlignment(.center)
                    }
                    if playback.activeID != nil {
                        Button {
                            playback.stop()
                            close()
                        } label: {
                            Text("结束回听")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.journalMuted)
                                .padding(.vertical, 8)
                                .padding(.horizontal, 16)
                                .background(Color.journalRaised.opacity(0.55), in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.journalLine.opacity(0.6), lineWidth: 0.75))
                        }
                        .buttonStyle(JournalPressStyle(pressedScale: 0.95, pressedOpacity: 0.8))
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 8)
                .padding(.bottom, 26)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
        }
        .sensoryFeedback(.selection, trigger: detent)
        .sensoryFeedback(.selection, trigger: playback.rate)
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("原音回听")
                    .font(.caption.weight(.semibold))
                    .tracking(1.2)
                    .foregroundStyle(Color.journalGold)
                Text(statusText)
                    .font(.caption2)
                    .foregroundStyle(Color.journalMuted)
            }
            Spacer()
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0.04)) {
                    detent = detent == .medium ? .large : .medium
                }
            } label: {
                Image(systemName: detent == .medium ? "chevron.up" : "chevron.down")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.journalGold)
                    .frame(width: 38, height: 38)
                    .background(Color.journalCard, in: Circle())
                    .overlay(Circle().strokeBorder(Color.journalLine.opacity(0.6), lineWidth: 0.75))
            }
            .buttonStyle(JournalPressStyle(pressedScale: 0.9, pressedOpacity: 0.82))
            .accessibilityIdentifier("player-detent")
            .accessibilityLabel(detent == .medium ? "展开播放器" : "收起播放器")
            Button { close() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.journalPaper)
                    .frame(width: 38, height: 38)
                    .background(Color.journalCard, in: Circle())
                    .overlay(Circle().strokeBorder(Color.journalLine.opacity(0.6), lineWidth: 0.75))
            }
            .buttonStyle(JournalPressStyle(pressedScale: 0.9, pressedOpacity: 0.82))
            .accessibilityIdentifier("player-close")
            .accessibilityLabel("关闭播放器")
        }
    }

    private var controls: some View {
        HStack(spacing: 28) {
            Button {
                playback.skip(by: -15)
            } label: {
                skipLabel("gobackward.15")
            }
            .disabled(!canControl)
            .opacity(canControl ? 1 : 0.38)
            .accessibilityLabel("后退 15 秒")

            let playSize: CGFloat = compact ? 58 : 68
            if playback.activeID != nil && playback.duration == 0 {
                ProgressView()
                    .tint(Color.journalGold)
                    .frame(width: playSize, height: playSize)
            } else {
                Button { playback.pauseOrResume() } label: {
                    ZStack {
                        Circle().fill(LinearGradient(colors: [Color.journalGoldFillLight, Color.journalGoldFill],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                        Image(systemName: playback.playing ? "pause.fill" : "play.fill")
                            .font(.system(size: compact ? 21 : 24, weight: .bold))
                            .foregroundStyle(Color.journalOnGold)
                            .offset(x: playback.playing ? 0 : 2)
                    }
                    .frame(width: playSize, height: playSize)
                    .shadow(color: Color.journalShadow.opacity(0.18), radius: 10, y: 6)
                }
                .buttonStyle(JournalPressStyle(pressedScale: 0.92, pressedOpacity: 0.85))
                .disabled(playback.activeID == nil)
                .opacity(playback.activeID == nil ? 0.45 : 1)
                .accessibilityIdentifier("player-play")
                .accessibilityLabel(playback.playing ? "暂停" : "播放")
                .accessibilityValue(statusText)
            }

            Button {
                playback.skip(by: 15)
            } label: {
                skipLabel("goforward.15")
            }
            .disabled(!canControl)
            .opacity(canControl ? 1 : 0.38)
            .accessibilityLabel("前进 15 秒")
        }
        .frame(maxWidth: .infinity)
    }

    private var speedBar: some View {
        HStack(spacing: 6) {
            ForEach(Playback.supportedRates, id: \.self) { option in
                let selected = abs(playback.rate - option) < 0.01
                Button {
                    playback.setRate(option)
                } label: {
                    Text(formatPlaybackRate(option))
                        .font(.caption.weight(selected ? .bold : .medium))
                        .monospacedDigit()
                        .foregroundStyle(selected ? Color.journalOnGold : Color.journalMuted)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(selected ? Color.journalGoldFill : Color.journalCard.opacity(0.65), in: Capsule())
                        .overlay(Capsule().strokeBorder(selected ? Color.clear : Color.journalLine.opacity(0.6), lineWidth: 0.75))
                }
                .buttonStyle(JournalPressStyle(pressedScale: 0.92, pressedOpacity: 0.8))
            }
        }
        .disabled(!canControl)
        .opacity(canControl ? 1 : 0.45)
    }

    private func skipLabel(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(Color.journalGold)
            .frame(width: 46, height: 46)
            .background(Color.journalCard.opacity(0.7), in: Circle())
            .overlay(Circle().strokeBorder(Color.journalLine.opacity(0.7), lineWidth: 0.75))
    }
}

private struct JournalPlaybackDial: View {
    let progress: Double
    let playing: Bool
    let compact: Bool
    let reduceMotion: Bool

    var body: some View {
        let size: CGFloat = compact ? 82 : 188
        ZStack {
            Circle()
                .fill(LinearGradient(colors: [Color.journalDeepRaised, Color.journalDeep],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8))
                .shadow(color: Color.journalShadow.opacity(0.18), radius: 18, y: 10)
            ticks(size: size)
            Circle()
                .trim(from: 0, to: min(max(progress, 0), 1))
                .stroke(LinearGradient(colors: [Color.journalGoldFillLight, Color.journalGoldFill],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(compact ? 8 : 10)
                .animation(reduceMotion ? nil : .linear(duration: 0.15), value: progress)
            Circle()
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 0.8)
                .padding(size * 0.22)
            VStack(spacing: compact ? 3 : 7) {
                Image(systemName: "waveform")
                    .font(.system(size: compact ? 19 : 28, weight: .semibold))
                    .foregroundStyle(Color.journalGoldLight)
                Text(playing ? "正在播放" : "原音回听")
                    .font(.system(size: compact ? 10 : 11, weight: .medium))
                    .foregroundStyle(Color.journalOnDeepMuted)
            }
        }
        .frame(width: size, height: size)
        .background(Circle().fill(Color.journalGold.opacity(0.06)).blur(radius: 26))
        .accessibilityHidden(true)
    }

    private func ticks(size: CGFloat) -> some View {
        Canvas { context, canvasSize in
            let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
            let radius = min(canvasSize.width, canvasSize.height) / 2
            for index in 0..<24 {
                let angle = -Double.pi / 2 + Double(index) / 24 * 2 * Double.pi
                let outer = radius - 22
                let inner = outer - (index % 6 == 0 ? 9 : 5)
                var path = Path()
                path.move(to: CGPoint(x: center.x + CGFloat(cos(angle)) * outer,
                                      y: center.y + CGFloat(sin(angle)) * outer))
                path.addLine(to: CGPoint(x: center.x + CGFloat(cos(angle)) * inner,
                                         y: center.y + CGFloat(sin(angle)) * inner))
                context.stroke(path,
                               with: .color(Color.journalGoldLight.opacity(index % 6 == 0 ? 0.55 : 0.18)),
                               lineWidth: index % 6 == 0 ? 1.4 : 0.8)
            }
        }
    }
}

private struct JournalScrubber: View {
    let elapsed: TimeInterval
    let duration: TimeInterval
    let enabled: Bool
    let onSeek: (TimeInterval) -> Void
    @State private var dragFraction: Double?

    var body: some View {
        let fraction = dragFraction ?? (duration > 0 ? min(max(elapsed / duration, 0), 1) : 0)
        let preview = dragFraction.map { $0 * duration } ?? elapsed
        VStack(spacing: 7) {
            GeometryReader { proxy in
                let width = proxy.size.width
                let thumbX = min(max(width * fraction - 7, 0), max(0, width - 14))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.journalLine.opacity(0.8)).frame(height: 4)
                    Capsule()
                        .fill(LinearGradient(colors: [Color.journalGoldFillLight, Color.journalGoldFill],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(4, width * fraction), height: 4)
                    Circle()
                        .fill(Color.journalGoldFillLight)
                        .frame(width: 14, height: 14)
                        .shadow(color: Color.journalShadow.opacity(0.18), radius: 3, y: 1)
                        .offset(x: thumbX)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard enabled, duration > 0, width > 0 else { return }
                            dragFraction = min(max(value.location.x / width, 0), 1)
                        }
                        .onEnded { value in
                            guard enabled, duration > 0, width > 0 else {
                                dragFraction = nil
                                return
                            }
                            let next = min(max(value.location.x / width, 0), 1)
                            onSeek(next * duration)
                            dragFraction = nil
                        }
                )
            }
            .frame(height: 28)
            HStack {
                Text(journalClock(preview)).monospacedDigit()
                Spacer()
                Text(journalClock(duration)).monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(Color.journalMuted)
        }
        .opacity(enabled ? 1 : 0.45)
        .allowsHitTesting(enabled)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue("\(journalClock(elapsed)) / \(journalClock(duration))")
        .accessibilityAdjustableAction { direction in
            guard enabled, duration > 0 else { return }
            let next = direction == .increment ? min(duration, elapsed + 15) : max(0, elapsed - 15)
            onSeek(next)
        }
    }
}
