import PassportCore
import SwiftUI

struct JournalDevice: View {
    @ObservedObject var model: AppModel
    let navigate: (JournalRoute) -> Void
    @State private var confirmForget = false

    private var state: SyncState { model.syncState }

    var body: some View {
        let activity = JournalDeviceActivity(state)
        JournalScroll {
            JournalPageHeader(title: "设备", eyebrow: "AI PASSPORT · BLE", action: { model.sync.scan() }, actionLabel: "扫描")
            JournalCard {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        JournalDeviceSignal(activity: activity)
                            .frame(width: 44, height: 44)
                            .background(activity.color.opacity(0.12), in: Circle())
                        VStack(alignment: .leading, spacing: 4) {
                            Text(state.deviceName ?? "AI Passport").font(.headline)
                            Text(activity.title).font(.subheadline.weight(.medium)).foregroundStyle(activity.color)
                        }
                        Spacer()
                        if state.connected, state.throughputKBps > 0.1 {
                            Text(String(format: "%.1f KB/s", state.throughputKBps))
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(Color.journalGold)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Color.journalGold.opacity(0.12), in: Capsule())
                        }
                    }
                    Text(state.message).font(.subheadline).foregroundStyle(Color.journalMuted)
                    if state.connected, let status = state.status {
                        HStack {
                            stat("电量", status.battery.map { "\($0)%" } ?? "未知",
                                 accent: state.lowBattery ? .journalDanger : .journalPaper)
                            stat("录音", status.recording ? "进行中" : "待机",
                                 accent: status.recording ? .journalDanger : .journalPaper)
                            stat("待传", String(status.pending),
                                 accent: status.pending > 0 ? .journalGold : .journalPaper)
                        }
                        if state.lowBattery {
                            Label("卡片电量较低，请尽快充电以免中断录音", systemImage: "battery.25")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.journalDanger)
                        }
                        if status.cacheCritical {
                            Label("卡片存储告急，请保持连接等待同步释放空间", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.journalDanger)
                        }
                    }
                }
            }
            if state.selected == nil {
                JournalButton(label: "扫描附近设备", primary: true) { model.sync.scan() }.disabled(state.scanning)
            } else {
                HStack(spacing: 10) {
                    JournalButton(label: "恢复同步", primary: true) { model.sync.resume() }
                    JournalButton(label: "暂停接收") { model.sync.pause() }
                }
                Button(role: .destructive) { confirmForget = true } label: {
                    Label("忘记此设备 / 切换卡片", systemImage: "link.badge.plus")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.journalDanger)
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.plain)
            }

            if state.scanning || (state.selected == nil && !state.cards.isEmpty) {
                Text("附近设备").font(.subheadline.weight(.medium)).foregroundStyle(Color.journalFaint)
                if state.cards.isEmpty { ProgressView("正在扫描，靠近 AI Passport 设备…") }
                ForEach(state.cards) { card in
                    Button { model.sync.select(card.id) } label: {
                        JournalCard {
                            JournalLinkRow(icon: "antenna.radiowaves.left.and.right", title: card.name,
                                           subtitle: "\(card.id.uuidString.suffix(8)) · \(card.rssi) dBm")
                        }
                    }.buttonStyle(.plain)
                }
            }
            Button { navigate(.diagnostics) } label: {
                JournalCard {
                    JournalLinkRow(icon: "clock.arrow.circlepath", title: "同步与诊断记录", subtitle: "BLE、CRC、ACK、吞吐与重传")
                }
            }.buttonStyle(.plain)
        }
        .alert("忘记已配对的卡片？", isPresented: $confirmForget) {
            Button("忘记设备", role: .destructive) { model.sync.forgetDevice() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将断开连接并清除 App 内记录的设备绑定，已同步到 iPhone 的录音和转录不会删除。")
        }
    }

    private func stat(_ label: String, _ value: String, accent: Color = .journalPaper) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(value).font(.subheadline.weight(.semibold)).foregroundStyle(accent).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(Color.journalFaint)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct JournalDiagnostics: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let state = model.syncState
        JournalScroll {
            JournalPageHeader(title: "同步与诊断记录", eyebrow: "PASSPORT · BLE")
            JournalCard {
                VStack(alignment: .leading, spacing: 11) {
                    LabeledContent("ATT 写入容量", value: state.maxWriteCommand == 0 ? "待测" : "\(state.maxWriteCommand) B")
                    LabeledContent("最大实收通知", value: state.maxPacket == 0 ? "待测" : "\(state.maxPacket) B")
                    LabeledContent("当前吞吐", value: state.throughputKBps > 0.1 ? String(format: "%.1f KB/s", state.throughputKBps) : "空闲")
                    if !state.log.isEmpty {
                        ShareLink(item: state.log.joined(separator: "\n")) {
                            Label("导出同步日志", systemImage: "square.and.arrow.up")
                        }
                    }
                }.font(.subheadline)
            }
            ForEach(Array(state.log.suffix(120).reversed().enumerated()), id: \.offset) { row in
                Text(row.element).font(.caption.monospaced()).textSelection(.enabled)
                    .foregroundStyle(Color.journalMuted).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

enum JournalAppearance: String, CaseIterable {
    case system = "跟随系统", light = "白天模式", dark = "黑夜模式"

    var scheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

struct JournalSettings: View {
    @Binding var appearance: JournalAppearance
    @ObservedObject var model: AppModel
    @ObservedObject var transcripts: JournalTranscription
    @ObservedObject var ai: JournalAI
    @ObservedObject var privacyLock: PrivacyLock
    let navigate: (JournalRoute) -> Void
    @State private var confirm = false
    @State private var demo = false
    @State private var note: String?

    var body: some View {
        JournalScroll {
            JournalPageHeader(title: "设置", eyebrow: "声记")
            JournalAppearancePicker(selection: $appearance)
            heading("设备与接收")
            link(.device, "antenna.radiowaves.left.and.right", "AI Passport 设备", model.syncState.message)
            heading("智能与记忆")
            link(.transcription, "mic", "转录模型", "本地 SenseVoice · \(transcripts.language.shortLabel)")
            link(.ai, "sparkles", "AI 与隐私边界", ai.connection.map { "\($0.provider.label) · \($0.model) · 已验证" } ?? "未配置 · 对话/云端重点/回顾待连接")
            heading("隐私与安全")
            JournalCard {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(isOn: Binding(
                        get: { privacyLock.enabled },
                        set: { next in Task { await privacyLock.toggleEnabled(next) } }
                    )) {
                        Label("\(privacyLock.biometricName) 隐私锁", systemImage: privacyLock.biometricIcon)
                            .font(.subheadline.weight(.semibold))
                    }
                    .tint(Color.journalGold)
                    Text("开启后进入后台自动模糊画面，重新打开时需验证 \(privacyLock.biometricName)。")
                        .font(.caption).foregroundStyle(Color.journalMuted)
                    if let authError = privacyLock.authError {
                        Text(authError).font(.caption).foregroundStyle(Color.journalDanger)
                    }
                }
            }
            heading("我的档案")
            link(.storage, "folder", "存储、清理与导出", "空间占用、原音保留与 ZIP 档案")
            link(.diagnostics, "clock.arrow.circlepath", "同步与诊断记录", "BLE、CRC、重传与模拟标记")
            heading("联调")
            JournalCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text("模拟蓝牙输入").font(.headline)
                    Text("导入测试录音样例以体验转写与 AI 流程。模拟数据会单独标注，可随时在存储页一键清除。")
                        .font(.caption).foregroundStyle(Color.journalMuted)
                    if demo { ProgressView("正在导入") }
                    else { JournalButton(label: "导入模拟样例") { confirm = true } }
                    if let note { Text(note).font(.caption).foregroundStyle(Color.journalSage) }
                }
            }
            link(.about, "info.circle", "版本与协议", "声记 · iPhone")
        }.alert("导入模拟样例？", isPresented: $confirm) {
            Button("开始模拟") {
                demo = true
                model.sync.importDemo { success in
                    demo = false
                    note = success ? "模拟样例已导入。" : "导入失败，请查看同步与诊断记录。"
                }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("导入共享的 11 秒录音样例，完成后可在时光页回听。") }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.journalFaint).padding(.top, 4)
    }

    private func link(_ route: JournalRoute, _ icon: String, _ title: String, _ subtitle: String) -> some View {
        Button { navigate(route) } label: {
            JournalCard { JournalLinkRow(icon: icon, title: title, subtitle: subtitle) }
        }.buttonStyle(.plain)
    }
}

private struct JournalAppearancePicker: View {
    @Binding var selection: JournalAppearance
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))

        JournalCard(inset: 14) {
            VStack(alignment: .leading, spacing: 12) {
                Text("外观").font(.headline).accessibilityAddTraits(.isHeader)
                layout {
                    ForEach(JournalAppearance.allCases, id: \.self) { option in
                        choice(option)
                    }
                }
            }
        }
    }

    private func choice(_ option: JournalAppearance) -> some View {
        let selected = option == selection
        return Button { selection = option } label: {
            VStack(spacing: 7) {
                HStack(spacing: 0) {
                    switch option {
                    case .system:
                        sample(dark: false)
                        sample(dark: true)
                    case .light: sample(dark: false)
                    case .dark: sample(dark: true)
                    }
                }
                .frame(height: 46)
                .clipShape(.rect(cornerRadius: 9))
                .overlay(alignment: .topTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(Color.journalOnGold, Color.journalSelection)
                            .font(.system(size: 16, weight: .semibold))
                            .padding(4)
                    }
                }
                .accessibilityHidden(true)
                Text(option.rawValue)
                    .font(.caption.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.journalPaper : Color.journalMuted)
            }
            .padding(5).padding(.bottom, 3)
            .frame(maxWidth: .infinity)
            .background(Color.journalInk.opacity(0.52), in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(selected ? Color.journalGold : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(option.rawValue)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func sample(dark: Bool) -> some View {
        let ink = Color.journal(dark ? 0x17231B : 0xEFEBDD)
        let paper = Color.journal(dark ? 0x2B3A30 : 0xFFFCF4)
        let accent = Color.journal(dark ? 0xBAD3BC : 0x486751)
        return VStack(alignment: .leading, spacing: 4) {
            Capsule().fill(accent).frame(width: 14, height: 3)
            RoundedRectangle(cornerRadius: 4)
                .fill(paper)
                .overlay(alignment: .leading) {
                    Image(systemName: "waveform").font(.system(size: 8, weight: .medium))
                        .foregroundStyle(accent).padding(.leading, 5)
                }
        }
        .padding(6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ink)
    }
}

struct JournalAbout: View {
    var body: some View {
        JournalScroll {
            JournalPageHeader(title: "关于", eyebrow: "PASSPORT")
            JournalCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text("声记").font(.system(.title2, design: .serif, weight: .semibold))
                    Text("iPhone 旗舰版 · BLE v1 · 离线 SenseVoice").foregroundStyle(Color.journalMuted)
                    Text("0.2.0 (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""))")
                        .font(.caption).foregroundStyle(Color.journalFaint)
                }
            }
        }
    }
}

struct JournalStorage: View {
    @ObservedObject var model: AppModel
    @ObservedObject var transcripts: JournalTranscription
    @State private var summary: StorageSummary?
    @State private var archive: URL?
    @State private var tempFolder: URL?
    @State private var busy = false
    @State private var message: String?
    @State private var error: String?
    @State private var confirmClearDemo = false
    @State private var cleanupDays: Int?

    var body: some View {
        JournalScroll {
            JournalPageHeader(title: "存储、清理与导出", eyebrow: "PASSPORT · 档案")
            JournalCard {
                VStack(alignment: .leading, spacing: 12) {
                    Text("本地占用").font(.headline)
                    if let summary {
                        HStack {
                            metric("原音占用", journalByteSize(summary.audioBytes))
                            metric("录音会话", "\(summary.sessionCount) 段")
                            metric("转录句数", "\(transcripts.all.count) 句")
                        }
                        Text("音频目录已设置排除 iCloud 备份，不会占用您的 iCloud 云盘空间。")
                            .font(.caption).foregroundStyle(Color.journalMuted)
                    } else {
                        ProgressView("正在统计存储…")
                    }
                }
            }

            JournalCard {
                VStack(alignment: .leading, spacing: 11) {
                    Text("原音空间清理").font(.headline)
                    Text("仅清理指定天数前的原始音频文件，文字转录、重点总结和待办会完整保留。")
                        .font(.caption).foregroundStyle(Color.journalMuted)
                    HStack(spacing: 8) {
                        JournalButton(label: "清理 7 天前") { cleanupDays = 7 }
                        JournalButton(label: "清理 30 天前") { cleanupDays = 30 }
                        JournalButton(label: "清理 90 天前") { cleanupDays = 90 }
                    }
                    if let summary, summary.demoSegments > 0 {
                        Divider().overlay(Color.journalLine.opacity(0.6))
                        Button(role: .destructive) { confirmClearDemo = true } label: {
                            Label("一键清除模拟样例（\(summary.demoSegments) 段）", systemImage: "trash")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.journalDanger)
                                .frame(maxWidth: .infinity, minHeight: 38)
                        }
                        .buttonStyle(.plain)
                    }
                    if let message {
                        Text(message).font(.caption).foregroundStyle(Color.journalSage)
                    }
                }
            }

            JournalCard {
                VStack(alignment: .leading, spacing: 9) {
                    Text("导出 ZIP 档案").font(.headline)
                    Text("将已同步的原始 Ogg Opus 与本地转录打包为可迁移的标准 ZIP。")
                        .font(.caption).foregroundStyle(Color.journalMuted)
                    if busy { ProgressView("正在打包") }
                    else if let archive {
                        ShareLink(item: archive) {
                            Label("分享 ZIP 档案", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.journalOnGold)
                                .frame(maxWidth: .infinity, minHeight: 46)
                                .background(LinearGradient(colors: [Color.journalGoldFillLight, Color.journalGoldFill],
                                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                                            in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                        }
                    } else {
                        JournalButton(label: "生成 ZIP 档案", primary: true, action: prepare)
                            .disabled(model.sessions.isEmpty)
                    }
                    if let error { Text(error).font(.caption).foregroundStyle(Color.journalDanger) }
                }
            }
        }
        .task { await reloadSummary() }
        .onDisappear { cleanupTempArchive() }
        .alert("清除全部模拟样例？", isPresented: $confirmClearDemo) {
            Button("清除", role: .destructive) {
                model.sync.deleteDemoData { ok in
                    if ok {
                        transcripts.removeDeviceSessions(devicePrefix: BluetoothSync.demoDevice.uuidString)
                        message = "已清除所有模拟样例录音与转录。"
                        Task { await reloadSummary() }
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅移除带有“模拟”标记的测试数据，不会影响真实卡片或本机录音。")
        }
        .alert("清理过期原音？", isPresented: Binding(
            get: { cleanupDays != nil },
            set: { if !$0 { cleanupDays = nil } }
        )) {
            Button("确认清理", role: .destructive) {
                guard let days = cleanupDays else { return }
                cleanupDays = nil
                model.sync.cleanupOldAudio(days: days) { removed in
                    message = removed > 0 ? "已释放 \(removed) 段过期原音文件。" : "没有超过 \(days) 天的原音文件需要清理。"
                    Task { await reloadSummary() }
                }
            }
            Button("取消", role: .cancel) { cleanupDays = nil }
        } message: {
            Text("将删除 \(cleanupDays ?? 30) 天前的原始 Ogg 音频文件，文字转录和 AI 总结会完整保留。")
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.subheadline.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(Color.journalFaint)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reloadSummary() async {
        summary = await model.sync.storageSummary()
    }

    private func cleanupTempArchive() {
        if let tempFolder {
            try? FileManager.default.removeItem(at: tempFolder)
            self.tempFolder = nil
        }
    }

    private func prepare() {
        cleanupTempArchive()
        let list = model.sessions.flatMap(\.entries).compactMap(\.recording)
        let rows = list.compactMap { row in row.audio.map { ZIPArchive.Entry(path: "audio/\(row.id).ogg", source: $0) } }
        let allTranscripts = transcripts.all
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let (folder, zipURL) = try await Task.detached {
                    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let textURL = folder.appendingPathComponent("transcripts.txt")
                    let content = allTranscripts.map { "\(journalDate($0.date, "day")) \(journalDate($0.date, "clock")) \($0.text)" }
                        .joined(separator: "\n")
                    try Data(content.utf8).write(to: textURL)
                    let destination = folder.appendingPathComponent("声记-导出.zip")
                    try ZIPArchive.write([.init(path: "transcripts.txt", source: textURL)] + rows, to: destination)
                    return (folder, destination)
                }.value
                tempFolder = folder
                archive = zipURL
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
