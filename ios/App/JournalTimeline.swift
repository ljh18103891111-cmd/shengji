import PassportCore
import SwiftUI
import UIKit

struct LocatedEntry: Identifiable {
    let session: RecordingSession
    let entry: TimelineEntry
    var id: String { entry.id }

    @MainActor func play(_ playback: Playback, from offset: UInt64? = nil, title: String? = nil) {
        let sample = offset ?? entry.offset
        let audioRows = session.entries.compactMap { row -> (offset: UInt64, recording: Recording)? in
            guard let rec = row.recording, rec.begin.kind == .audio, rec.audio != nil, rec.begin.samples > 0 else {
                return nil
            }
            return (row.offset, rec)
        }
        guard !audioRows.isEmpty else { return }

        // Compute cumulative continuous offset across all audio segments in this session
        var trackSeconds: TimeInterval = 0
        var matched = false
        for item in audioRows {
            let end = item.offset + UInt64(item.recording.begin.samples)
            if sample >= item.offset && sample < end {
                trackSeconds += Double(sample - item.offset) / 16_000
                matched = true
                break
            }
            if sample < item.offset {
                matched = true
                break
            }
            trackSeconds += Double(item.recording.begin.samples) / 16_000
        }
        if !matched {
            trackSeconds = 0
        }

        let displayTitle = title ?? (journalDate(entry.date, "weekday") + " · " + journalDate(entry.date, "hour"))
        playback.play(audioRows.map(\.recording), title: displayTitle, at: trackSeconds)
    }
}

struct JournalHourData: Identifiable {
    let date: Date
    let rows: [LocatedEntry]
    var id: Date { date }
    var audio: [LocatedEntry] { rows.filter { $0.entry.recording?.begin.kind == .audio } }
    var markers: [LocatedEntry] { rows.filter { $0.entry.recording?.begin.kind == .marker || $0.entry.recording?.marked == true } }
    var missing: [LocatedEntry] { rows.filter { $0.entry.recording == nil } }
    var gaps: [LocatedEntry] { rows.filter { $0.entry.recording?.begin.kind == .knownGap } }
    var seconds: TimeInterval { audio.reduce(0) { $0 + $1.entry.duration } }
    var sessions: Int { Set(audio.map(\.session.id)).count }
    var distinctSessions: [RecordingSession] {
        var seen: Set<String> = []
        return rows.compactMap { item in
            seen.insert(item.session.id).inserted ? item.session : nil
        }
    }
    var display: String { startLabel + "—" + endLabel }
    var startLabel: String { journalDate(date, "hour") }
    var endLabel: String { journalDate(date.addingTimeInterval(3_600), "hour") }
    var durationText: String { journalShortDuration(seconds) }

    static func build(_ sessions: [RecordingSession]) -> [Self] {
        let all = sessions.flatMap { session in
            session.entries.filter { ![.start, .stop].contains($0.recording?.begin.kind) }
                .map { LocatedEntry(session: session, entry: $0) }
        }
        return Dictionary(grouping: all) { item in
            Calendar.current.dateInterval(of: .hour, for: item.entry.date)?.start ?? item.entry.date
        }.map { date, rows in Self(date: date, rows: rows.sorted { $0.entry.date < $1.entry.date }) }
            .sorted { $0.date < $1.date }
    }
}

struct JournalTimeline: View {
    @ObservedObject var model: AppModel
    @ObservedObject var transcripts: JournalTranscription
    let playback: Playback
    @ObservedObject var ai: JournalAI
    @ObservedObject var phoneRecorder: PhoneRecorder
    let navigate: (JournalRoute) -> Void
    @Binding var selected: Date
    @State private var review = false
    @State private var showCalendar = false
    @Namespace private var dayPill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let grouping = model.hoursByDay
        let date = selected
        let hours = grouping[date] ?? []
        JournalScroll(bottomInset: 48) {
            header
            if let micError = phoneRecorder.error {
                JournalCard(color: Color.journalDanger.opacity(0.1), inset: 12, border: Color.journalDanger.opacity(0.28)) {
                    Label(micError, systemImage: "mic.slash.fill")
                        .font(.caption)
                        .foregroundStyle(Color.journalDanger)
                }
            }
            dates(recorded: Set(grouping.keys))
            if !hours.isEmpty {
                dayRhythm(hours)
                dayHealth(hours)
                dailyRecap(day: date, hours: hours)
                JournalSectionHeader(title: "这一天的小时", detail: "\(hours.count) 个小时")
                ForEach(hours) { hour in
                    Button { navigate(.hour(hour.date)) } label: { hourCard(hour) }
                        .buttonStyle(JournalPressStyle(pressedScale: 0.982, pressedOpacity: 0.92))
                        .accessibilityIdentifier("hour-card")
                        .accessibilityHint("打开小时详情")
                }
            } else {
                emptyTimeline(firstRecording: grouping.isEmpty, latest: grouping.keys.max())
            }
        }
        .sensoryFeedback(.selection, trigger: selected)
        .sheet(isPresented: $showCalendar) {
            ZStack {
                JournalBackground()
                JournalScroll {
                    HStack {
                        Text("选择日期").font(.title2.weight(.semibold))
                        Spacer()
                        JournalIcon("xmark", label: "关闭日历") { showCalendar = false }
                    }.padding(.top, 12)
                    JournalCalendar(recorded: Set(grouping.keys), selected: selected) { day in
                        select(day)
                        showCalendar = false
                    }
                    if let newer = grouping.keys.max() {
                        JournalButton(label: "最近有录音 · " + journalDate(newer, "chip"), primary: true) {
                            select(newer)
                            showCalendar = false
                        }
                    }
                }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $review) {
            ZStack {
                JournalBackground()
                JournalScroll {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("每日回顾").font(.system(.title2, design: .serif, weight: .semibold))
                            Text(journalDate(date, "weekday"))
                                .font(.caption).foregroundStyle(Color.journalMuted)
                        }
                        Spacer()
                        JournalIcon("xmark", label: "关闭每日回顾") { review = false }
                    }.padding(.top, 12)
                    JournalInsights(id: JournalAI.insightKey(date, daily: true),
                                    date: date,
                                    paragraphs: hours.flatMap { transcripts.paragraphs(hour: $0.date) },
                                    ai: ai, summary: true, daily: true) { paragraph in
                        if let row = model.audio(at: paragraph) {
                            row.play(playback, from: paragraph.startSample)
                            review = false
                        }
                    }
                    JournalButton(label: "完成") { review = false }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    private func select(_ day: Date) {
        let target = Calendar.current.startOfDay(for: day)
        guard !Calendar.current.isDate(target, inSameDayAs: selected) else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.30, extraBounce: 0.08)) {
            selected = target
        }
    }

    private var header: some View {
        let activity = JournalDeviceActivity(model.syncState)
        return HStack(spacing: 8) {
            Text("时光")
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            Button {
                Task { await phoneRecorder.toggle(sync: model.sync) }
            } label: {
                Image(systemName: phoneRecorder.recording ? "stop.fill" : "mic.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(phoneRecorder.recording ? Color.white : Color.journalGold)
                    .frame(width: 44, height: 44)
                    .background(phoneRecorder.recording ? Color.journalDanger : Color.journalCard, in: Circle())
                    .overlay(Circle().strokeBorder(
                        phoneRecorder.recording ? Color.journalDanger : Color.journalLine.opacity(0.6),
                        lineWidth: 0.75
                    ))
            }
            .buttonStyle(JournalPressStyle(pressedScale: 0.9, pressedOpacity: 0.82))
            .accessibilityLabel(phoneRecorder.recording ? "停止本机录音" : "开始本机录音")
            .sensoryFeedback(.impact(weight: .medium), trigger: phoneRecorder.recording)

            Button { navigate(.device) } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        JournalDeviceSignal(activity: activity)
                        Text(activity.title).font(.subheadline.weight(.semibold)).fixedSize()
                    }
                    .padding(.horizontal, 12)
                    JournalDeviceSignal(activity: activity).frame(width: 44)
                }
                .frame(minHeight: 44)
                .foregroundStyle(activity.color)
                .background(activity.color.opacity(0.1), in: Capsule())
                .overlay(Capsule().strokeBorder(activity.color.opacity(0.23)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("设备")
            .accessibilityValue(activity.title)
            JournalIcon("gearshape", label: "设置") { navigate(.settings) }
        }
        .padding(.top, 20)
        .padding(.bottom, 8)
    }

    private func dates(recorded: Set<Date>) -> some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let weekStart = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        let anchor = min(selected, weekStart)
        let visible = (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: anchor) }
        return JournalCard(inset: 15) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(journalDate(selected, "day"))
                            .font(.system(.title3, design: .serif, weight: .semibold))
                        HStack(spacing: 5) {
                            if let relative = relativeJournalDay(selected) {
                                Text(relative)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.journalGold)
                                Text("·").font(.caption).foregroundStyle(Color.journalFaint)
                            }
                            Text(journalDate(selected, "weekdayOnly"))
                                .font(.caption).foregroundStyle(Color.journalMuted)
                        }
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 2)
                    if selected < weekStart {
                        Button("回到今天") { select(today) }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.journalGold)
                            .frame(minHeight: 44)
                    }
                    Button { showCalendar = true } label: {
                        Image(systemName: "calendar")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(Color.journalGold)
                            .frame(width: 44, height: 44)
                            .background(Color.journalGold.opacity(0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.journalGold.opacity(0.16), lineWidth: 0.75))
                    }
                    .buttonStyle(JournalPressStyle(pressedScale: 0.9, pressedOpacity: 0.82))
                    .accessibilityLabel("打开日历")
                }
                HStack(spacing: 4) {
                    ForEach(visible, id: \.self) { day in
                        dayCell(day, calendar: calendar, recorded: recorded)
                    }
                }
            }
        }
    }

    private func dayCell(_ day: Date, calendar: Calendar, recorded: Set<Date>) -> some View {
        let isSelected = calendar.isDate(day, inSameDayAs: selected)
        let hasRecordings = recorded.contains(calendar.startOfDay(for: day))
        let relative = relativeJournalDay(day)
        let selection = Color.adaptive(0x294738, 0xBDD3BB)
        let onSelection = Color.adaptive(0xFCFAF0, 0x152619)
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        return Button { select(day) } label: {
            VStack(spacing: 5) {
                Text(relative ?? journalDate(day, "weekdayShort"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isSelected ? onSelection.opacity(0.75) : Color.journalMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                Text(String(calendar.component(.day, from: day)))
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? onSelection : Color.journalPaper)
                Circle()
                    .fill(hasRecordings ? (isSelected ? onSelection : Color.journalGold) : .clear)
                    .frame(width: 4, height: 4)
            }
            .frame(maxWidth: .infinity, minHeight: 64)
            .background {
                if isSelected {
                    shape.fill(selection).matchedGeometryEffect(id: "selectedDay", in: dayPill)
                }
            }
            .overlay {
                if isSelected {
                    shape.strokeBorder(Color.white.opacity(0.13), lineWidth: 0.75)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(JournalPressStyle(pressedScale: 0.94, pressedOpacity: 0.84))
        .accessibilityLabel(relative ?? journalDate(day, "chip"))
        .accessibilityValue(hasRecordings ? "有录音" : "无录音")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("day-\(calendar.component(.month, from: day))-\(calendar.component(.day, from: day))")
    }

    private func emptyTimeline(firstRecording: Bool, latest: Date?) -> some View {
        JournalCard(inset: 22) {
            VStack(spacing: 14) {
                ZStack {
                    Circle().strokeBorder(Color.journalSage.opacity(0.18)).frame(width: 72, height: 72)
                    Circle().fill(Color.journalSage.opacity(0.1)).frame(width: 56, height: 56)
                    Image(systemName: "waveform")
                        .font(.system(size: 25, weight: .medium))
                        .foregroundStyle(Color.journalSage)
                }
                .accessibilityHidden(true)
                VStack(spacing: 7) {
                    Text(firstRecording ? "还没有录音" : "这一天没有录音")
                        .font(.system(.title3, design: .serif, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(firstRecording ? "连接 AI Passport 自动同步，或点右上角麦克风直接用 iPhone 留声。"
                                       : "换一天看看，或直接开始一段新的录音。")
                        .font(.subheadline)
                        .foregroundStyle(Color.journalMuted)
                        .multilineTextAlignment(.center)
                }
                if let latest {
                    JournalButton(label: "去看 \(journalDate(latest, "chip"))", primary: true) {
                        select(latest)
                    }
                    .padding(.top, 2)
                } else {
                    JournalButton(label: "用 iPhone 开始留声", primary: true) {
                        Task { await phoneRecorder.start(sync: model.sync) }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .padding(.top, 4)
    }

    private func dayRhythm(_ hours: [JournalHourData]) -> some View {
        let calendar = Calendar.current
        let byHour = Dictionary(grouping: hours) { calendar.component(.hour, from: $0.date) }
        let peak = max(hours.map(\.seconds).max() ?? 0, 1)
        return VStack(spacing: 7) {
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(0..<24, id: \.self) { index in
                    let bucket = byHour[index]?.first
                    let ratio = bucket.map { min(1, $0.seconds / peak) } ?? 0
                    Button {
                        if let bucket { navigate(.hour(bucket.date)) }
                    } label: {
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            Capsule()
                                .fill(bucket == nil
                                      ? AnyShapeStyle(Color.journalFaint.opacity(0.28))
                                      : AnyShapeStyle(LinearGradient(colors: [Color.journalGoldFillLight, Color.journalGoldFill],
                                                                     startPoint: .top, endPoint: .bottom)))
                                .frame(width: 5, height: bucket == nil ? 3 : 7 + 19 * ratio)
                        }
                        .frame(maxWidth: .infinity, minHeight: 30, alignment: .bottom)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(JournalPressStyle(pressedScale: 0.84, pressedOpacity: 0.75))
                    .disabled(bucket == nil)
                    .accessibilityLabel("\(index) 点")
                    .accessibilityValue(bucket.map { journalShortDuration($0.seconds) } ?? "无录音")
                }
            }
            HStack {
                Text("00"); Spacer(); Text("06"); Spacer(); Text("12"); Spacer(); Text("18"); Spacer(); Text("24")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(Color.journalFaint)
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 4)
    }

    @ViewBuilder private func dayHealth(_ hours: [JournalHourData]) -> some View {
        let hasGaps = hours.contains { !$0.gaps.isEmpty }
        let hasMissing = hours.contains { !$0.missing.isEmpty }
        if hasGaps || hasMissing {
            HStack(spacing: 8) {
                if hasGaps { JournalBadge(title: "有设备缺录", color: .journalDanger) }
                if hasMissing { JournalBadge(title: "有待补传", color: .journalSage) }
                Spacer()
            }
            .padding(.top, 2)
        }
    }

    private func dailyRecap(day: Date, hours: [JournalHourData]) -> some View {
        let key = JournalAI.insightKey(day, daily: true)
        let stored = ai.storedInsight(for: day, daily: true)
        let paragraphs = hours.flatMap { transcripts.paragraphs(hour: $0.date) }
        let pendingActions = ai.actionItems(for: day).filter { !$0.completed }.count
        let total = hours.reduce(0) { $0 + $1.seconds }
        let highlights = stored?.highlights.count ?? 0
        let headline: String = {
            if let stored {
                if let display = stored.displayHeadline, !display.isEmpty { return display }
                return stored.summary
            }
            if ai.generating.contains(key) { return "正在把这一天的声音，整理成一段回顾。" }
            if let first = paragraphs.first { return first.text }
            return Calendar.current.isDateInToday(day) ? "今天还在继续。" : "这一天留下了几段声音。"
        }()
        let shape = RoundedRectangle(cornerRadius: 27, style: .continuous)
        return Button { review = true } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Label("每日回顾", systemImage: "sun.horizon.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.journalGoldLight)
                    Spacer()
                    if ai.generating.contains(key) {
                        ProgressView().controlSize(.small).tint(Color.journalGoldLight)
                    } else if pendingActions > 0 {
                        Text("\(pendingActions) 项待办")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.journalOnGold)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.journalGoldFill, in: Capsule())
                    }
                }
                ZStack(alignment: .bottomLeading) {
                    JournalDayInk(hours: hours)
                        .frame(height: 86)
                        .mask(LinearGradient(colors: [.white, .white, .clear],
                                             startPoint: .top, endPoint: .bottom))
                    HStack(alignment: .lastTextBaseline, spacing: 6) {
                        Text("已录")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.journalGoldLight)
                        Text(journalShortDuration(total))
                            .font(.system(size: 34, weight: .regular, design: .serif))
                            .monospacedDigit()
                            .foregroundStyle(Color.journalOnDeep)
                        Spacer()
                        Text("\(paragraphs.count) 句转写")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.journalOnDeepMuted)
                            .monospacedDigit()
                    }
                    .padding(.bottom, 2)
                }
                .padding(.top, 8)
                Text(headline)
                    .font(.system(size: 22, weight: .regular, design: .serif))
                    .foregroundStyle(Color.journalOnDeep)
                    .lineLimit(3)
                    .lineSpacing(5)
                    .padding(.top, 8)
                HStack(spacing: 6) {
                    Image(systemName: highlights > 0 ? "sparkles" : "text.quote")
                        .font(.caption2)
                    Text(highlights > 0 ? "\(highlights) 个重点" : "点击展开回顾")
                    Spacer()
                    Text("查看回顾")
                    Image(systemName: "arrow.up.right")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.journalOnDeepMuted)
                .padding(.top, 14)
            }
            .padding(20)
            .background {
                shape.fill(LinearGradient(colors: [Color.journalDeepRaised, Color.journalDeep],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(alignment: .topTrailing) {
                        RadialGradient(colors: [Color.journalGoldLight.opacity(0.13), .clear],
                                       center: .topTrailing, startRadius: 0, endRadius: 190)
                            .clipShape(shape)
                    }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
            .shadow(color: Color.journalShadow.opacity(0.16), radius: 18, y: 10)
            .contentShape(shape)
        }
        .buttonStyle(JournalPressStyle(pressedScale: 0.985, pressedOpacity: 0.94))
        .accessibilityLabel("每日回顾")
        .accessibilityValue(headline)
        .accessibilityHint("打开这一天的回顾")
    }

    private func hourCard(_ hour: JournalHourData) -> some View {
        let paragraphs = transcripts.paragraphs(hour: hour.date)
        let key = JournalAI.insightKey(hour.date)
        let stored = ai.storedInsight(for: hour.date, daily: false)
        let sameHeadline = stored?.displayHeadline == stored?.summary
        return JournalCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(hour.startLabel)
                        .font(.system(size: 27, weight: .semibold, design: .serif))
                        .monospacedDigit()
                    Text("— \(hour.endLabel)")
                        .font(.system(size: 13, weight: .medium, design: .serif))
                        .foregroundStyle(Color.journalMuted)
                        .monospacedDigit()
                    if hour.isDemo { JournalBadge(title: "模拟", color: .journalGold) }
                    if hour.isPhone { JournalBadge(title: "本机", color: .journalSage) }
                    Spacer(minLength: 3)
                    Text(hour.durationText)
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.journalGold)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.journalGold.opacity(0.1), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.journalGold.opacity(0.16), lineWidth: 0.75))
                }
                contentPreview(hour, paragraphs: paragraphs, stored: stored, key: key, sameHeadline: sameHeadline)
                HStack(spacing: 5) {
                    Text("\(paragraphs.count) 句转录")
                    if let stored, !stored.highlights.isEmpty {
                        Text("·")
                        Text("\(stored.highlights.count) 个重点").foregroundStyle(Color.journalSage)
                    } else if !hour.markers.isEmpty {
                        Text("·")
                        Text("\(hour.markers.count) 个标记")
                    }
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.journalGold)
                        .frame(width: 28, height: 28)
                        .background(Color.journalGold.opacity(0.1), in: Circle())
                }
                .font(.caption)
                .foregroundStyle(Color.journalMuted)
            }
        }
    }

    @ViewBuilder
    private func contentPreview(_ hour: JournalHourData, paragraphs: [TranscriptParagraph],
                                stored: JournalInsight?, key: String, sameHeadline: Bool) -> some View {
        if let stored {
            Text(stored.displayHeadline ?? stored.summary)
                .font(.system(size: 18, weight: .semibold, design: .serif))
                .lineSpacing(3)
                .lineLimit(2)
            if !sameHeadline {
                Text(stored.summary)
                    .font(.subheadline)
                    .foregroundStyle(Color.journalMuted)
                    .lineSpacing(3)
                    .lineLimit(2)
            }
        } else if ai.generating.contains(key) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(Color.journalGold)
                Text("正在整理这一小时").font(.subheadline).foregroundStyle(Color.journalMuted)
            }
        } else if transcripts.running && paragraphs.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(Color.journalGold)
                Text("正在离线转录").font(.subheadline).foregroundStyle(Color.journalMuted)
            }
        } else if let error = ai.insightErrors[key] {
            Text("总结暂未生成 · " + error)
                .font(.caption)
                .foregroundStyle(Color.journalMuted)
                .lineLimit(2)
        } else {
            ForEach(Array(paragraphs.prefix(2))) { paragraph in
                HStack(alignment: .top, spacing: 9) {
                    Text(journalDate(paragraph.date, "clock"))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.journalGold)
                    Text(paragraph.text)
                        .font(.subheadline)
                        .lineSpacing(3)
                        .lineLimit(2)
                }
            }
        }
    }
}

private struct JournalDayInk: View {
    let hours: [JournalHourData]
    private let gold = Color.journalGoldLight

    var body: some View {
        Canvas { context, size in
            guard size.width > 1, size.height > 1 else { return }
            let width = CGFloat(size.width)
            let height = CGFloat(size.height)
            let calendar = Calendar.current
            var buckets = Array(repeating: TimeInterval(0), count: 24)
            for hour in hours {
                let idx = calendar.component(.hour, from: hour.date)
                if (0..<24).contains(idx) {
                    buckets[idx] += hour.seconds
                }
            }
            let peak = max(buckets.max() ?? 0, 1)
            let normalized = buckets.map { CGFloat(min(1, max(0, $0 / peak))) }

            // Smooth Gaussian-like influence so the curve flows gracefully without sharp step elbows
            func smoothEnergy(at t: CGFloat) -> CGFloat {
                let pos = t * 23.0
                var sum: CGFloat = 0
                for (i, val) in normalized.enumerated() where val > 0.0001 {
                    let dist = pos - CGFloat(i)
                    let weight = exp(-(dist * dist) / 2.2)
                    sum += val * weight
                }
                return min(1, sum)
            }

            var guide = Path()
            guide.move(to: CGPoint(x: 0, y: height * 0.54))
            guide.addLine(to: CGPoint(x: width, y: height * 0.54))
            context.stroke(guide, with: .color(Color.journalOnDeep.opacity(0.07)), lineWidth: 0.6)

            for layer in 0..<4 {
                var path = Path()
                let baseline = height * (0.42 + CGFloat(layer) * 0.14)
                let amplitude = height * (0.09 - CGFloat(layer) * 0.013)
                for step in 0...96 {
                    let t = CGFloat(step) / 96
                    let energy = smoothEnergy(at: t)
                    let wave = sin(Double(t) * .pi * 2.0 + Double(layer) * 0.65) * 0.62
                        + sin(Double(t) * .pi * 4.5 + 0.9) * 0.2
                    let y = max(3, min(height - 3,
                                       baseline - CGFloat(wave) * amplitude - energy * height * 0.16))
                    let point = CGPoint(x: t * width, y: y)
                    if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                context.stroke(path,
                               with: .color(gold.opacity(0.34 - Double(layer) * 0.055)),
                               lineWidth: layer == 0 ? 1.25 : 0.8)
            }

            for (index, value) in normalized.enumerated() where value > 0.0001 {
                let x = (CGFloat(index) + 0.5) * width / 24
                let barHeight = 4 + value * height * 0.26
                let rect = CGRect(x: x - 1.2, y: height - barHeight - 2, width: 2.4, height: barHeight)
                context.fill(Path(roundedRect: rect, cornerRadius: 1.2), with: .color(gold.opacity(0.4)))
            }
        }
        .clipped()
        .accessibilityHidden(true)
    }
}

extension JournalHourData {
    var isDemo: Bool { audio.contains { $0.entry.recording?.device == BluetoothSync.demoDevice } }
    var isPhone: Bool { audio.contains { $0.entry.recording?.device == BluetoothSync.phoneDevice } }
}

struct JournalHour: View {
    let date: Date
    @ObservedObject var model: AppModel
    @ObservedObject var playback: Playback
    @ObservedObject var transcripts: JournalTranscription
    @ObservedObject var ai: JournalAI
    let openPlayer: () -> Void
    let openChat: () -> Void
    @State private var mode = 0
    @State private var segmentsOpen = false
    @State private var integrityOpen = false
    @State private var editingParagraph: TranscriptParagraph?
    @State private var editingText = ""
    @State private var copiedNotice = false
    @State private var confirmDeleteHour = false
    @Namespace private var modePill
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let hour = model.hours.first { $0.date == date }
        let paragraphs = transcripts.paragraphs(hour: date)
        let activeParagraphID = activeParagraph(in: paragraphs)?.id

        ScrollViewReader { proxy in
            JournalScroll(bottomInset: 48) {
                HStack(spacing: 12) {
                    JournalIcon("arrow.left", label: "返回") { dismiss() }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("时光 · 小时").font(.caption.weight(.medium)).tracking(1.2).foregroundStyle(Color.journalFaint)
                        Text("这一小时").font(.system(.title2, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    }
                    Spacer()
                    if let hour {
                        Menu {
                            if !paragraphs.isEmpty {
                                Button {
                                    let combined = paragraphs.map { "\(journalDate($0.date, "clock")) \($0.text)" }.joined(separator: "\n")
                                    UIPasteboard.general.string = combined
                                    copiedNotice = true
                                } label: {
                                    Label("复制本小时全部转录", systemImage: "doc.on.doc")
                                }
                            }
                            Button {
                                for session in hour.distinctSessions {
                                    transcripts.retranscribe(sessionID: session.id, sessions: model.sessions)
                                }
                            } label: {
                                Label("重新离线转写", systemImage: "arrow.clockwise")
                            }
                            Divider()
                            Button(role: .destructive) { confirmDeleteHour = true } label: {
                                Label("删除本小时录音", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 16, weight: .semibold))
                                .frame(width: 44, height: 44)
                                .background(Color.journalCard, in: Circle())
                                .overlay(Circle().strokeBorder(Color.journalLine.opacity(0.6), lineWidth: 0.75))
                                .foregroundStyle(Color.journalPaper)
                        }
                        .accessibilityLabel("更多操作")
                    }
                }
                .padding(.top, 12)
                .padding(.bottom, 6)

                if copiedNotice {
                    Text("已复制到剪贴板")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.journalSage)
                        .transition(.opacity)
                        .task {
                            try? await Task.sleep(for: .seconds(1.8))
                            copiedNotice = false
                        }
                }

                if let hour {
                    hero(hour, paragraphs: paragraphs)
                    audioDock(hour)
                    modeSwitcher
                    Group {
                        if mode == 0 {
                            transcriptContent(hour, paragraphs: paragraphs, activeParagraphID: activeParagraphID)
                        } else {
                            JournalInsights(id: JournalAI.insightKey(hour.date),
                                            date: hour.date,
                                            paragraphs: paragraphs, ai: ai,
                                            summary: mode == 2, onPlay: { paragraph in
                                if let row = model.audio(at: paragraph) {
                                    row.play(playback, from: paragraph.startSample)
                                }
                            })
                        }
                    }
                    .id(mode)
                    .transition(reduceMotion ? .identity : .opacity)
                } else {
                    JournalEmpty(title: "没有找到这一小时", details: "回到时光，选择有录音的日期。")
                }
            }
            .onChange(of: activeParagraphID) { _, newID in
                guard mode == 0, playback.playing, let newID else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.35)) {
                    proxy.scrollTo("p-\(newID)", anchor: .center)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: mode)
        .sensoryFeedback(.selection, trigger: mode)
        .sheet(item: $editingParagraph) { paragraph in
            ZStack {
                JournalBackground()
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("编辑转录文字").font(.headline)
                            Text(journalDate(paragraph.date, "clock"))
                                .font(.caption.monospacedDigit()).foregroundStyle(Color.journalGold)
                        }
                        Spacer()
                        JournalIcon("xmark", label: "取消编辑") { editingParagraph = nil }
                    }
                    TextEditor(text: $editingText)
                        .scrollContentBackground(.hidden)
                        .padding(12)
                        .frame(minHeight: 150)
                        .background(Color.journalCard, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.journalLine.opacity(0.75), lineWidth: 0.75))
                    JournalButton(label: "保存修改", primary: true) {
                        transcripts.updateParagraphText(id: paragraph.id, text: editingText)
                        editingParagraph = nil
                    }
                    .disabled(editingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Spacer()
                }
                .padding(20)
            }
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
        .alert("删除本小时的录音会话？", isPresented: $confirmDeleteHour) {
            Button("删除", role: .destructive) {
                guard let hour else { return }
                if isCurrentHour(hour) { playback.stop() }
                for session in hour.distinctSessions {
                    if let rec = session.entries.compactMap(\.recording).first {
                        model.sync.deleteSession(device: rec.device, session: rec.begin.session)
                    }
                    transcripts.removeSession(session.id)
                }
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将从本机永久删除本小时涉及的录音原音与对应转录文字。")
        }
    }

    private func activeParagraph(in paragraphs: [TranscriptParagraph]) -> TranscriptParagraph? {
        guard playback.activeID != nil, let sessionID = playback.activeSessionID else { return nil }
        let sample = playback.currentSample
        return paragraphs.first { p in
            p.session == sessionID && sample >= p.startSample && sample < p.endSample
        }
    }

    private func hero(_ hour: JournalHourData, paragraphs: [TranscriptParagraph]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(hour.startLabel)
                    .font(.system(size: 43, weight: .regular, design: .serif))
                    .monospacedDigit()
                Text("— \(hour.endLabel)")
                    .font(.system(size: 19, weight: .medium, design: .serif))
                    .foregroundStyle(Color.journalMuted)
                    .monospacedDigit()
            }
            .lineLimit(1)
            .minimumScaleFactor(0.62)
            .accessibilityElement(children: .combine)
            HStack(spacing: 6) {
                Text(journalDate(date, "weekday"))
                    .foregroundStyle(Color.journalMuted)
                Text("·").foregroundStyle(Color.journalFaint)
                Text(hour.durationText)
                    .fontWeight(.semibold)
                    .foregroundStyle(Color.journalGold)
                    .monospacedDigit()
                if hour.isDemo { JournalBadge(title: "模拟", color: .journalGold) }
                if hour.isPhone { JournalBadge(title: "本机", color: .journalSage) }
            }
            .font(.subheadline)
            HStack(spacing: 7) {
                JournalBadge(title: "\(paragraphs.count) 句")
                JournalBadge(title: "\(hour.sessions) 段会话")
            }
        }
    }

    @ViewBuilder
    private func audioDock(_ hour: JournalHourData) -> some View {
        let active = isCurrentHour(hour)
        let playing = active && playback.playing
        let count = hour.audio.count
        let progress = playback.duration > 0 ? min(max(playback.elapsed / playback.duration, 0), 1) : 0
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        if count > 0 {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Button { toggleAudio(hour) } label: {
                        ZStack {
                            Circle().fill(LinearGradient(colors: [Color.journalGoldFillLight, Color.journalGoldFill],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                            Image(systemName: playing ? "pause.fill" : "play.fill")
                                .font(.system(size: 19, weight: .bold))
                                .foregroundStyle(Color.journalOnGold)
                                .offset(x: playing ? 0 : 1.5)
                        }
                        .frame(width: 52, height: 52)
                        .shadow(color: Color.journalShadow.opacity(0.16), radius: 6, y: 3)
                    }
                    .buttonStyle(JournalPressStyle(pressedScale: 0.9, pressedOpacity: 0.82))
                    .accessibilityIdentifier("hour-audio-play")
                    .accessibilityLabel(playing ? "暂停原音" : "播放原音")
                    .accessibilityValue(active ? (playback.playing ? "正在播放" : "已暂停") : "未播放")

                    Button {
                        if !active { hour.audio.first?.play(playback) }
                        openPlayer()
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("原音回听")
                                    .font(.headline)
                                    .foregroundStyle(Color.journalOnDeep)
                                Text(active
                                     ? "\(playing ? "正在播放" : "已暂停") · \(journalClock(playback.elapsed)) / \(journalClock(playback.duration))"
                                     : "连续回听 · 共 \(hour.durationText)")
                                    .font(.caption)
                                    .foregroundStyle(Color.journalOnDeepMuted)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                            Spacer(minLength: 4)
                            if active {
                                Button {
                                    playback.cycleRate()
                                } label: {
                                    Text(formatPlaybackRate(playback.rate))
                                        .font(.caption2.weight(.bold))
                                        .monospacedDigit()
                                        .foregroundStyle(Color.journalGoldLight)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .background(Color.journalGoldLight.opacity(0.16), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("切换倍速")
                            }
                            Image(systemName: "chevron.up")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(Color.journalGoldLight)
                                .frame(width: 30, height: 30)
                                .background(Color.journalGoldLight.opacity(0.12), in: Circle())
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("hour-audio-expand")
                    .accessibilityLabel("展开原音播放器")
                }
                if active {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.12))
                            Capsule()
                                .fill(LinearGradient(colors: [Color.journalGoldFillLight, Color.journalGoldFill],
                                                     startPoint: .leading, endPoint: .trailing))
                                .frame(width: max(3, proxy.size.width * progress))
                        }
                    }
                    .frame(height: 3)
                    .padding(.top, 11)
                }
            }
            .padding(14)
            .background {
                shape.fill(LinearGradient(colors: [Color.journalDeepRaised, Color.journalDeep],
                                          startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(alignment: .trailing) {
                        RadialGradient(colors: [Color.journalGoldLight.opacity(0.12), .clear],
                                       center: .trailing, startRadius: 0, endRadius: 150)
                            .clipShape(shape)
                    }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.white.opacity(0.13), lineWidth: 0.75))
            .shadow(color: Color.journalShadow.opacity(0.14), radius: 14, y: 8)
        } else {
            JournalCard {
                HStack(spacing: 11) {
                    Image(systemName: "waveform.slash").foregroundStyle(Color.journalFaint)
                    Text("这一小时的原音已清理，保留文字转录").font(.subheadline).foregroundStyle(Color.journalMuted)
                }
            }
        }
    }

    private var modeSwitcher: some View {
        HStack(spacing: 3) {
            ForEach(Array(["转录", "重点", "总结"].enumerated()), id: \.offset) { index, label in
                Button { selectMode(index) } label: {
                    Text(label)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(mode == index ? Color.journalGold : Color.journalMuted)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background {
                            if mode == index {
                                Capsule()
                                    .fill(Color.journalGold.opacity(0.14))
                                    .matchedGeometryEffect(id: "hourMode", in: modePill)
                                    .overlay(Capsule().strokeBorder(Color.journalGold.opacity(0.2), lineWidth: 0.75))
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(mode == index ? .isSelected : [])
                .accessibilityIdentifier("hour-mode-\(index)")
            }
        }
        .padding(4)
        .background(Color.journalRaised.opacity(0.65), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.journalLine.opacity(0.6), lineWidth: 0.75))
        .padding(.top, 4)
    }

    private func selectMode(_ next: Int) {
        guard next != mode else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.26, extraBounce: 0.04)) {
            mode = next
        }
    }

    @ViewBuilder
    private func transcriptContent(_ hour: JournalHourData, paragraphs: [TranscriptParagraph], activeParagraphID: String?) -> some View {
        let gapTotal = hour.gaps.reduce(0) { $0 + $1.entry.duration }
        let missingTotal = hour.missing.reduce(0) { $0 + $1.entry.duration }
        if gapTotal > 0 || missingTotal > 0 {
            HStack(spacing: 7) {
                if gapTotal > 0 {
                    statusChip("缺录 \(journalShortDuration(gapTotal))", icon: "exclamationmark.triangle.fill",
                               color: .journalDanger)
                }
                if missingTotal > 0 {
                    statusChip("待补传 \(journalShortDuration(missingTotal))", icon: "arrow.down.circle",
                               color: .journalSage)
                }
                Spacer()
            }
        }
        if let error = playback.error {
            Text(error).font(.caption).foregroundStyle(Color.journalDanger)
        }
        if paragraphs.isEmpty {
            if hour.audio.isEmpty {
                JournalEmpty(title: "这一小时没有转写", details: "原音或文字还没有同步到这台 iPhone。")
            } else if transcripts.running {
                JournalCard {
                    HStack(spacing: 9) {
                        ProgressView().tint(Color.journalGold)
                        Text(transcripts.status ?? "正在离线转写").font(.subheadline).foregroundStyle(Color.journalMuted)
                    }
                }
            } else {
                JournalCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("这一段还没有转写").font(.headline)
                        Text("可以在本机运行 SenseVoice，生成可搜索的原话。")
                            .font(.caption).foregroundStyle(Color.journalMuted)
                        JournalButton(label: "离线转写", primary: true) { transcripts.start(model.sessions) }
                    }
                }
            }
        } else {
            JournalCard(inset: 14) {
                VStack(spacing: 0) {
                    ForEach(Array(paragraphs.enumerated()), id: \.element.id) { index, paragraph in
                        paragraphRow(paragraph, isActive: paragraph.id == activeParagraphID)
                            .id("p-\(paragraph.id)")
                        if index < paragraphs.count - 1 {
                            Divider()
                                .overlay(Color.journalLine.opacity(0.65))
                                .padding(.leading, 56)
                        }
                    }
                    HStack(spacing: 6) {
                        Image(systemName: "waveform").font(.caption2)
                        Text("本地转写 · SenseVoice Small INT8 / \(transcripts.language.shortLabel)")
                        Spacer()
                        Text("\(paragraphs.count) 句").monospacedDigit()
                    }
                    .font(.caption2)
                    .foregroundStyle(Color.journalFaint)
                    .padding(.top, 12)
                    .padding(.horizontal, 4)
                }
            }
        }
        if !hour.markers.isEmpty {
            JournalSectionHeader(title: "回听标记", detail: "\(hour.markers.count) 个")
            ForEach(hour.markers) { marker in
                Button { marker.play(playback) } label: {
                    JournalCard(inset: 13) {
                        JournalLinkRow(icon: "bookmark.fill",
                                       title: marker.entry.recording?.marked == true ? "我的标记" : "设备标记",
                                       subtitle: journalDate(marker.entry.date, "clock"))
                    }
                }
                .buttonStyle(JournalPressStyle(pressedScale: 0.98, pressedOpacity: 0.9))
            }
        }
        if !hour.audio.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                        segmentsOpen.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Label("原音片段", systemImage: "waveform")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(hour.audio.count) 段")
                            .font(.caption)
                            .foregroundStyle(Color.journalMuted)
                            .monospacedDigit()
                        Image(systemName: segmentsOpen ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.journalGold)
                    }
                    .foregroundStyle(Color.journalPaper)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if segmentsOpen {
                    VStack(spacing: 8) {
                        ForEach(hour.audio) { item in
                            audioRow(item)
                        }
                    }
                    .padding(.top, 4)
                }
            }
            .padding(.horizontal, 2)
        }
        integritySection(hour)
    }

    private func paragraphRow(_ paragraph: TranscriptParagraph, isActive: Bool) -> some View {
        let located = model.audio(at: paragraph)
        let bookmarked = paragraph.isBookmarked
        return HStack(alignment: .top, spacing: 11) {
            VStack(spacing: 7) {
                Text(journalDate(paragraph.date, "clock"))
                    .font(.caption2.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .allowsTightening(true)
                    .foregroundStyle(isActive ? Color.journalGold : Color.journalMuted)
                Button {
                    if isActive {
                        playback.pauseOrResume()
                    } else if let located {
                        located.play(playback, from: paragraph.startSample)
                    }
                } label: {
                    Image(systemName: isActive && playback.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(isActive ? Color.journalOnGold : Color.journalGold)
                        .frame(width: 30, height: 30)
                        .background(isActive ? Color.journalGoldFill : Color.journalGold.opacity(0.11), in: Circle())
                }
                .buttonStyle(JournalPressStyle(pressedScale: 0.88, pressedOpacity: 0.8))
                .disabled(located == nil)
                .opacity(located == nil ? 0.35 : 1)
                .accessibilityLabel(isActive && playback.playing
                                    ? "暂停 \(journalDate(paragraph.date, "clock"))"
                                    : "回听 \(journalDate(paragraph.date, "clock"))")
            }
            .frame(width: 52)

            VStack(alignment: .leading, spacing: 6) {
                Text(paragraph.text)
                    .font(.body)
                    .lineSpacing(5)
                    .foregroundStyle(isActive ? Color.journalPaper : Color.journalPaper.opacity(0.92))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if paragraph.displayTag != nil || paragraph.edited == true {
                    HStack(spacing: 6) {
                        if let tag = paragraph.displayTag {
                            Text(tag)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(Color.journalSage)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.journalSage.opacity(0.12), in: Capsule())
                        }
                        if paragraph.edited == true {
                            Text("已编辑")
                                .font(.caption2)
                                .foregroundStyle(Color.journalFaint)
                        }
                    }
                }
            }

            VStack(spacing: 6) {
                Button {
                    transcripts.toggleBookmark(paragraphID: paragraph.id)
                } label: {
                    Image(systemName: bookmarked ? "bookmark.fill" : "bookmark")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(bookmarked ? Color.journalGold : Color.journalFaint)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(JournalPressStyle(pressedScale: 0.86, pressedOpacity: 0.75))
                .sensoryFeedback(.impact(weight: .light), trigger: bookmarked)
                .accessibilityLabel(bookmarked ? "取消标记" : "标记")

                Menu {
                    Button {
                        UIPasteboard.general.string = paragraph.text
                        copiedNotice = true
                    } label: {
                        Label("复制原话", systemImage: "doc.on.doc")
                    }
                    Button {
                        editingText = paragraph.text
                        editingParagraph = paragraph
                    } label: {
                        Label("编辑纠错", systemImage: "pencil")
                    }
                    ShareLink(item: "\(journalDate(paragraph.date, "day")) \(journalDate(paragraph.date, "clock"))\n\(paragraph.text)") {
                        Label("分享此段", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        ai.prefillNewChat("关于 \(journalDate(paragraph.date, "clock")) 提到的“\(paragraph.text.prefix(40))”，帮我梳理一下要点：")
                        openChat()
                    } label: {
                        Label("向声记 AI 追问", systemImage: "sparkles")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.journalFaint)
                        .frame(width: 30, height: 24)
                }
                .accessibilityLabel("段落操作")
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 6)
        .background(isActive ? Color.journalGold.opacity(0.08) : .clear,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contextMenu {
            Button {
                UIPasteboard.general.string = paragraph.text
                copiedNotice = true
            } label: {
                Label("复制原话", systemImage: "doc.on.doc")
            }
            Button {
                editingText = paragraph.text
                editingParagraph = paragraph
            } label: {
                Label("编辑纠错", systemImage: "pencil")
            }
            Button {
                transcripts.toggleBookmark(paragraphID: paragraph.id)
            } label: {
                Label(bookmarked ? "取消书签" : "收藏书签", systemImage: bookmarked ? "bookmark.slash" : "bookmark")
            }
            Button {
                ai.prefillNewChat("关于 \(journalDate(paragraph.date, "clock")) 提到的“\(paragraph.text.prefix(40))”，帮我进一步整理：")
                openChat()
            } label: {
                Label("向声记 AI 追问", systemImage: "sparkles")
            }
        }
    }

    @ViewBuilder
    private func audioRow(_ item: LocatedEntry) -> some View {
        let row = item.entry.recording
        let active = row?.id == playback.activeID
        if let row {
            JournalCard(inset: 12) {
                HStack(spacing: 10) {
                    Button {
                        if active { playback.pauseOrResume() } else { item.play(playback) }
                    } label: {
                        Label("\(journalDate(item.entry.date, "clock")) · \(journalShortDuration(item.entry.duration))",
                              systemImage: active && playback.playing ? "pause.circle.fill" : "play.circle")
                            .font(.subheadline)
                            .foregroundStyle(Color.journalGold)
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    if !row.acknowledged { JournalBadge(title: "等待 ACK") }
                    Button { model.sync.toggleMark(row) } label: {
                        Image(systemName: row.marked ? "bookmark.fill" : "bookmark")
                            .foregroundStyle(row.marked ? Color.journalGold : Color.journalFaint)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(row.marked ? "取消标记" : "标记")
                }
            }
        }
    }

    @ViewBuilder
    private func integritySection(_ hour: JournalHourData) -> some View {
        if !hour.gaps.isEmpty || !hour.missing.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                        integrityOpen.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Label("完整性详情", systemImage: "shield.lefthalf.filled")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(hour.gaps.count + hour.missing.count) 项")
                            .font(.caption)
                            .foregroundStyle(Color.journalMuted)
                        Image(systemName: integrityOpen ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.journalGold)
                    }
                    .foregroundStyle(Color.journalPaper)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if integrityOpen {
                    if !hour.gaps.isEmpty {
                        section("设备明确缺录")
                        ForEach(hour.gaps) { gap in
                            gapCard(gap, icon: "exclamationmark.triangle.fill",
                                    title: "设备短暂中断 \(journalShortDuration(gap.entry.duration))",
                                    detail: "录音期间麦克风或存储出现短暂中断。", color: .journalDanger)
                        }
                    }
                    if !hour.missing.isEmpty {
                        section("待补传")
                        ForEach(hour.missing) { gap in
                            gapCard(gap, icon: "arrow.down.circle",
                                    title: "数据待补齐 \(journalShortDuration(gap.entry.duration))",
                                    detail: "下次连接卡片时会自动补传。", color: .journalSage)
                        }
                    }
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private func toggleAudio(_ hour: JournalHourData) {
        if isCurrentHour(hour) {
            playback.pauseOrResume()
        } else {
            hour.audio.first?.play(playback)
        }
    }

    private func isCurrentHour(_ hour: JournalHourData) -> Bool {
        guard playback.activeID != nil, let current = playback.currentDate else { return false }
        return Calendar.current.isDate(current, equalTo: hour.date, toGranularity: .hour)
    }

    private func statusChip(_ title: String, icon: String, color: Color) -> some View {
        Label(title, systemImage: icon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .background(color.opacity(0.1), in: Capsule())
            .overlay(Capsule().strokeBorder(color.opacity(0.16), lineWidth: 0.75))
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(Color.journalFaint).padding(.top, 2)
    }

    private func gapCard(_ gap: LocatedEntry, icon: String, title: String, detail: String, color: Color) -> some View {
        JournalCard(color: color.opacity(0.09), inset: 13) {
            HStack(spacing: 11) {
                Image(systemName: icon).foregroundStyle(color)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).foregroundStyle(color).font(.subheadline)
                    Text(detail).font(.caption).foregroundStyle(Color.journalMuted)
                }
                Spacer()
                Text(journalDate(gap.entry.date, "clock")).font(.caption).foregroundStyle(Color.journalFaint)
            }
        }
    }
}

extension AppModel {
    func audio(at paragraph: TranscriptParagraph) -> LocatedEntry? {
        guard let session = sessions.first(where: { $0.id == paragraph.session }),
              let entry = session.entries.first(where: {
                  guard let row = $0.recording, row.begin.kind == .audio else { return false }
                  return $0.offset <= paragraph.startSample && paragraph.startSample < $0.offset + UInt64(row.begin.samples)
              }) else { return nil }
        return LocatedEntry(session: session, entry: entry)
    }
}
