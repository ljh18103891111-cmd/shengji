import PassportCore
import SwiftUI

struct JournalChat: View {
    @ObservedObject var model: AppModel
    @ObservedObject var transcripts: JournalTranscription
    let playback: Playback
    @ObservedObject var ai: JournalAI
    let navigate: (JournalRoute) -> Void
    @State private var question = ""
    @State private var selectedDay: Date?
    @State private var scopeAllDays = false
    @State private var showHistory = false
    @State private var historyQuery = ""
    @State private var renamingThread: JournalConversation?
    @State private var renameText = ""

    var body: some View {
        let days = Array(Set(transcripts.all.map { Calendar.current.startOfDay(for: $0.date) })).sorted(by: >)
        let thread = ai.currentChat
        let effectiveDay: Date? = {
            if let thread { return thread.dateScope }
            return scopeAllDays ? nil : (selectedDay ?? days.first)
        }()
        let scope = transcripts.all.filter { paragraph in
            effectiveDay.map { Calendar.current.isDate($0, inSameDayAs: paragraph.date) } ?? true
        }
        let busy = thread.map { ai.busyChats.contains($0.id) } ?? false
        let liveReply = thread.flatMap { ai.streamingReplies[$0.id] }

        ScrollViewReader { scroll in
            JournalScroll(bottomInset: 24) {
                JournalHeader(title: "对话", subtitle: "沿着你的声音记录，连续追问与回溯。") {
                    JournalIcon("clock.arrow.circlepath", label: "聊天历史") { showHistory = true }
                    JournalIcon("square.and.pencil", label: "新建聊天", tint: .journalGold) {
                        ai.selectChat(nil)
                        question = ""
                        selectedDay = nil
                        scopeAllDays = false
                    }
                }
                HStack {
                    Menu {
                        Button("全部日期（跨天检索）") {
                            if thread != nil { ai.selectChat(nil) }
                            scopeAllDays = true
                            selectedDay = nil
                        }
                        if !days.isEmpty { Divider() }
                        ForEach(days, id: \.self) { candidate in
                            Button(relativeJournalDay(candidate) ?? journalDate(candidate, "day")) {
                                if thread != nil { ai.selectChat(nil) }
                                scopeAllDays = false
                                selectedDay = candidate
                            }
                        }
                    } label: {
                        Label(effectiveDay.map { relativeJournalDay($0) ?? journalDate($0, "day") } ?? "全部日期",
                              systemImage: "calendar")
                            .font(.subheadline.weight(.medium)).foregroundStyle(Color.journalGold)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Color.journalGold.opacity(0.1), in: Capsule())
                    }
                    Spacer()
                    Button("AI 设置") { navigate(.ai) }.font(.subheadline)
                }.padding(.vertical, 4)

                if thread?.messages.isEmpty != false && liveReply == nil {
                    JournalEmpty(title: "想回顾哪件事？", details: "你可以向声记提问今天或全部日期的录音细节，回复中的时间可直接跳回原音。", icon: "bubble.left")
                    HStack(spacing: 8) {
                        JournalButton(label: "今天有什么重点？") { question = "今天有什么重点？" }
                        JournalButton(label: "梳理待办事项") { question = "帮我梳理这段记录里的所有待办事项和约定。" }
                    }
                }
                if !ai.verified || !ai.allowsChat {
                    JournalButton(label: ai.verified ? "设置对话权限" : "配置 AI 连接", primary: true) { navigate(.ai) }
                }
                ForEach(thread?.messages ?? []) { message in
                    HStack {
                        if message.isQuestion { Spacer(minLength: 36) }
                        VStack(alignment: .leading, spacing: 6) {
                            if !message.isQuestion {
                                Label("声记 AI", systemImage: "sparkles")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.journalGold)
                            }
                            if message.isQuestion {
                                Text(message.text).font(.subheadline).lineSpacing(3).textSelection(.enabled)
                            } else {
                                JournalMarkdownText(text: message.text, paragraphs: scope) { paragraph in
                                    if let row = model.audio(at: paragraph) {
                                        row.play(playback, from: paragraph.startSample)
                                    }
                                }
                            }
                        }
                        .padding(14)
                        .background(message.isQuestion ? Color.journalRaised : Color.journalCard,
                                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(Color.journalLine.opacity(0.45), lineWidth: 0.6))
                        if !message.isQuestion { Spacer(minLength: 24) }
                    }
                    .frame(maxWidth: .infinity)
                }

                if busy, let id = thread?.id {
                    HStack {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini).tint(Color.journalGold)
                                Text("声记 AI 正在回复…")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.journalGold)
                                Spacer()
                                Button("停止") { ai.stopChat(id) }
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.journalMuted)
                            }
                            if let liveReply, !liveReply.isEmpty {
                                JournalMarkdownText(text: liveReply + " ▍")
                            }
                        }
                        .padding(14)
                        .background(Color.journalCard, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(Color.journalGold.opacity(0.28), lineWidth: 0.75))
                        Spacer(minLength: 24)
                    }
                    .frame(maxWidth: .infinity)
                }

                if let id = thread?.id, let error = ai.chatErrors[id] {
                    Text(error).font(.caption).foregroundStyle(Color.journalDanger)
                }
                if thread?.messages.last?.isQuestion == true, !busy, ai.verified, ai.allowsChat {
                    JournalButton(label: "重新获取回答") { ai.sendChat("", day: effectiveDay, paragraphs: scope, retry: true) }
                }
                if let error = ai.persistenceError { Text(error).font(.caption).foregroundStyle(Color.journalDanger) }
                Color.clear.frame(height: 1).id("end")
            }
            .onChange(of: thread?.messages.count ?? 0) { _, _ in
                withAnimation { scroll.scrollTo("end", anchor: .bottom) }
            }
            .onChange(of: liveReply?.count ?? 0) { _, _ in
                scroll.scrollTo("end", anchor: .bottom)
            }
            .safeAreaInset(edge: .bottom, spacing: 2) {
                HStack(spacing: 8) {
                    TextField("问问关于这段记录的事…", text: $question, axis: .vertical)
                        .lineLimit(1...4)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(Color.journalCard, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(Color.journalLine.opacity(0.65), lineWidth: 0.75))
                        .accessibilityIdentifier("chat-composer")
                    JournalIcon("arrow.up", label: "发送", tint: .journalGold) {
                        let input = question.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !input.isEmpty else { return }
                        ai.sendChat(input, day: effectiveDay, paragraphs: scope)
                        question = ""
                    }
                    .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || busy || !ai.verified || !ai.allowsChat)
                    .opacity(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                             || busy || !ai.verified || !ai.allowsChat ? 0.42 : 1)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial.opacity(0.65))
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .sheet(isPresented: $showHistory) { history }
        .onAppear {
            if let prompt = ai.takePrefill() { question = prompt }
        }
        .alert("重命名对话", isPresented: Binding(
            get: { renamingThread != nil },
            set: { if !$0 { renamingThread = nil } }
        )) {
            TextField("对话标题", text: $renameText)
            Button("保存") {
                if let target = renamingThread {
                    ai.renameChat(target.id, title: renameText)
                }
                renamingThread = nil
            }
            Button("取消", role: .cancel) { renamingThread = nil }
        }
    }

    private var history: some View {
        let query = historyQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let conversations = ai.conversations.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
        return ZStack {
            JournalBackground()
            JournalScroll {
                HStack {
                    Text("聊天历史").font(.title2.weight(.semibold))
                    Spacer()
                    JournalIcon("xmark", label: "关闭聊天历史") { showHistory = false }
                }.padding(.top, 10)
                TextField("搜索聊天标题", text: $historyQuery)
                    .padding(12).background(Color.journalCard, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.journalLine.opacity(0.6), lineWidth: 0.75))
                if conversations.isEmpty {
                    JournalEmpty(title: query.isEmpty ? "还没有聊天记录" : "没有匹配的聊天",
                                 details: "发送问题后，对话会保存在这台 iPhone。", icon: "bubble.left")
                }
                ForEach(conversations) { thread in
                    JournalCard {
                        HStack(spacing: 10) {
                            Button {
                                ai.selectChat(thread.id)
                                question = ""
                                showHistory = false
                            } label: {
                                JournalLinkRow(icon: "bubble.left", title: String(thread.title.prefix(100)),
                                               subtitle: journalDate(thread.updatedAt, "day") + " · " + journalDate(thread.updatedAt, "hour"))
                            }
                            .buttonStyle(.plain)

                            Menu {
                                Button {
                                    renameText = thread.title
                                    renamingThread = thread
                                } label: {
                                    Label("重命名", systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    ai.deleteChat(thread.id)
                                } label: {
                                    Label("删除对话", systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .foregroundStyle(Color.journalFaint)
                                    .frame(width: 30, height: 30)
                            }
                        }
                    }
                    .contextMenu {
                        Button {
                            renameText = thread.title
                            renamingThread = thread
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            ai.deleteChat(thread.id)
                        } label: {
                            Label("删除对话", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }
}

struct JournalSearch: View {
    @ObservedObject var model: AppModel
    @ObservedObject var transcripts: JournalTranscription
    @ObservedObject var playback: Playback
    @ObservedObject var ai: JournalAI
    let navigate: (JournalRoute) -> Void
    let openChat: () -> Void
    @AppStorage("passport.searchRecents") private var recentData: Data = Data()
    @State private var showScope = false
    @State private var scope: SearchScope = .all
    @State private var query = ""
    @State private var semantic = false
    @State private var result: [TranscriptParagraph] = []
    @State private var status: String?
    @State private var busy = false

    private enum SearchScope: Equatable {
        case all, recent(Int), day(Date)
        var label: String {
            switch self {
            case .all: return "全部日期"
            case .recent(1): return "今天"
            case let .recent(days): return "最近 \(days) 天"
            case let .day(day): return relativeJournalDay(day) ?? journalDate(day, "chip")
            }
        }
        func includes(_ date: Date) -> Bool {
            let calendar = Calendar.current
            switch self {
            case .all: return true
            case let .day(day): return calendar.isDate(day, inSameDayAs: date)
            case let .recent(days):
                let start = calendar.date(byAdding: .day, value: 1 - days, to: calendar.startOfDay(for: Date()))
                return start.map { date >= $0 } ?? false
            }
        }
    }

    private var recents: [String] { (try? JSONDecoder().decode([String].self, from: recentData)) ?? [] }

    var body: some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = semantic ? result : trimmed.isEmpty ? [] : transcripts.all.reversed().filter {
            scope.includes($0.date) && $0.text.localizedCaseInsensitiveContains(trimmed)
        }
        JournalScroll(bottomInset: 48) {
            JournalHeader(title: "搜索", subtitle: "从原话、关键词和语义线索里找。") {
                JournalIcon("calendar", label: "搜索日期范围", tint: .journalGold) { showScope = true }
            }
            HStack {
                Button { showScope = true } label: {
                    Label(scope.label, systemImage: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.journalGold.opacity(0.1), in: Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.journalGold)
                Spacer()
                if !trimmed.isEmpty && !matches.isEmpty {
                    Text("找到 \(matches.count) 条原话")
                        .font(.caption)
                        .foregroundStyle(Color.journalMuted)
                        .monospacedDigit()
                }
            }
            JournalCard(inset: 12) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(Color.journalGold)
                    TextField("搜索原话…", text: $query).submitLabel(.search).onSubmit {
                        remember(trimmed)
                        search()
                    }
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Color.journalFaint) }.buttonStyle(.plain)
                    }
                }
            }
            HStack(spacing: 8) {
                JournalButton(label: "关键词", primary: !semantic) { semantic = false }
                JournalButton(label: "AI 语义", primary: semantic) { semantic = true }
            }
            if semantic {
                if !ai.verified || !ai.allowsSemantic {
                    JournalButton(label: "设置语义搜索权限") { navigate(.ai) }
                } else if busy {
                    ProgressView("正在语义检索…")
                } else {
                    JournalButton(label: "运行语义搜索", primary: true, action: search).disabled(trimmed.isEmpty)
                }
            }
            if let status { Text(status).font(.subheadline).foregroundStyle(Color.journalMuted) }
            if !trimmed.isEmpty && matches.isEmpty && !busy && !semantic {
                JournalEmpty(title: "没有找到原话", details: "试试更短的关键词，或扩大搜索日期范围。", icon: "magnifyingglass")
            }
            if trimmed.isEmpty, !recents.isEmpty {
                JournalSectionHeader(title: "最近搜索")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(recents, id: \.self) { recent in
                            Button { query = recent } label: {
                                Label(recent, systemImage: "clock")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Color.journalPaper)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(Color.journalCard, in: Capsule())
                                    .overlay(Capsule().strokeBorder(Color.journalLine.opacity(0.65), lineWidth: 0.75))
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            ForEach(matches.prefix(160)) { item in
                JournalCard {
                    HStack(spacing: 10) {
                        Button {
                            remember(trimmed)
                            if let hour = Calendar.current.dateInterval(of: .hour, for: item.date) { navigate(.hour(hour.start)) }
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(journalDate(item.date, "weekday") + " · " + journalDate(item.date, "clock"))
                                    .font(.caption.monospacedDigit()).foregroundStyle(Color.journalGold)
                                highlightedText(item.text, keyword: semantic ? "" : trimmed)
                                    .font(.subheadline)
                                    .lineSpacing(3)
                                    .multilineTextAlignment(.leading)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain)
                        if let row = model.audio(at: item) {
                            JournalIcon("play.fill", label: "回听搜索结果", tint: .journalGold) {
                                remember(trimmed)
                                row.play(playback, from: item.startSample)
                            }
                        }
                    }
                }
            }
            JournalButton(label: "转到 AI 对话") {
                remember(trimmed)
                if !trimmed.isEmpty { ai.prefillNewChat(trimmed) }
                openChat()
            }
        }
        .sheet(isPresented: $showScope) { scopeSheet }
        .onChange(of: scope) { _, _ in result = []; status = nil }
        .onChange(of: query) { _, _ in result = []; status = nil }
        .scrollDismissesKeyboard(.interactively)
    }

    private func highlightedText(_ source: String, keyword: String) -> Text {
        guard !keyword.isEmpty else { return Text(source) }
        var attributed = AttributedString(source)
        var searchStart = attributed.startIndex
        while searchStart < attributed.endIndex,
              let range = attributed[searchStart...].range(of: keyword, options: .caseInsensitive) {
            attributed[range].foregroundColor = Color.journalGold
            attributed[range].font = .subheadline.weight(.bold)
            searchStart = range.upperBound
        }
        return Text(attributed)
    }

    private var scopeSheet: some View {
        let days = Set(model.hoursByDay.keys)
        let date: Date? = { if case let .day(date) = scope { return date }; return nil }()
        return ZStack {
            JournalBackground()
            JournalScroll {
                HStack {
                    Text("搜索范围").font(.title2.weight(.semibold))
                    Spacer()
                    JournalIcon("xmark", label: "关闭日期范围") { showScope = false }
                }.padding(.top, 10)
                HStack {
                    scopeButton(.recent(1))
                    scopeButton(.recent(7))
                }
                HStack {
                    scopeButton(.recent(30))
                    scopeButton(.all)
                }
                JournalCalendar(recorded: days, selected: date) { scope = .day($0); showScope = false }
            }
        }
    }

    private func scopeButton(_ filter: SearchScope) -> some View {
        JournalButton(label: filter.label, primary: scope == filter) { scope = filter; showScope = false }
    }

    private func remember(_ value: String) {
        guard !value.isEmpty else { return }
        let updated = Array(([value] + recents.filter { $0 != value }).prefix(12))
        if let data = try? JSONEncoder().encode(updated) { recentData = data }
    }

    private func search() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard semantic, ai.allowsSemantic, !busy, !q.isEmpty else { return }
        remember(q)
        let requestScope = scope
        let candidates = Array(transcripts.all.filter { requestScope.includes($0.date) }.suffix(100))
        guard !candidates.isEmpty else { status = "暂无可搜索的转录"; return }
        let lines = candidates.enumerated().map { "\($0.offset + 1) \($0.element.text)" }.joined(separator: "\n")
        busy = true
        status = nil
        Task {
            defer { busy = false }
            do {
                let answer = try await ai.ask(system: "从给出的编号和转录中挑选最多 8 条匹配查询的原话。输出严格 JSON 整数数组。",
                                              prompt: "查询：\(q)\n候选：\n\(lines)")
                let range = answer.range(of: #"\[[0-9,\s]*\]"#, options: .regularExpression)
                let json = range.map { String(answer[$0]) } ?? "[]"
                let indices = try JSONDecoder().decode([Int].self, from: Data(json.utf8))
                guard query.trimmingCharacters(in: .whitespacesAndNewlines) == q, scope == requestScope else { return }
                var seen: Set<Int> = []
                result = indices.prefix(8).compactMap { number in
                    guard (1...candidates.count).contains(number), seen.insert(number).inserted else { return nil }
                    return candidates[number - 1]
                }
                if result.isEmpty { status = "没有找到匹配的转录" }
            } catch { status = error.localizedDescription }
        }
    }
}

struct JournalInsights: View {
    let id: String
    var date: Date? = nil
    let paragraphs: [TranscriptParagraph]
    @ObservedObject var ai: JournalAI
    let summary: Bool
    var daily = false
    var onPlay: ((TranscriptParagraph) -> Void)?
    @State private var reminderToast: String?

    private var heading: String {
        if daily { return summary ? "每日回顾" : "当天重点" }
        return summary ? "这一小时的总结" : "这一小时的重点"
    }

    private var resolvedStored: JournalInsight? {
        if let date {
            return ai.storedInsight(for: date, daily: daily)
        }
        return ai.archive.insights[id]
    }

    private var dayActionItems: [JournalActionItem] {
        guard let target = date ?? paragraphs.first?.date else { return [] }
        return ai.actionItems(for: target)
    }

    var body: some View {
        let stored = resolvedStored
        let actions = dayActionItems
        VStack(alignment: .leading, spacing: 12) {
            JournalCard {
                VStack(alignment: .leading, spacing: 13) {
                    HStack(spacing: 8) {
                        Capsule().fill(Color.journalGold).frame(width: 15, height: 3)
                        Text(heading)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.journalGold)
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        if let stored {
                            Text("\(stored.highlights.count) 个重点")
                                .font(.caption)
                                .foregroundStyle(Color.journalMuted)
                                .monospacedDigit()
                        }
                    }
                    if let stored {
                        if summary {
                            summaryContent(stored)
                        } else {
                            highlightContent(stored)
                        }
                        Text("已保存 · " + journalDate(stored.updatedAt, "hour"))
                            .font(.caption2)
                            .foregroundStyle(Color.journalSage)
                    } else if paragraphs.isEmpty {
                        HStack(spacing: 9) {
                            Image(systemName: "text.alignleft").foregroundStyle(Color.journalFaint)
                            Text("完成离线转写后，可整理这一段记录。")
                                .font(.subheadline)
                                .foregroundStyle(Color.journalMuted)
                        }
                    } else if !ai.allowsInsights || !ai.verified {
                        localExcerpts
                    } else {
                        Text(daily ? "点击下方按钮，立即整理这一天的声音回顾。"
                                   : (summary ? "还没有这一小时的总结。" : "还没有提取这一小时的重点。"))
                            .font(.subheadline)
                            .foregroundStyle(Color.journalMuted)
                    }
                    if ai.generating.contains(id) {
                        HStack(spacing: 9) {
                            ProgressView().tint(Color.journalGold)
                            Text("正在生成并保存").font(.caption).foregroundStyle(Color.journalMuted)
                        }
                    } else if ai.verified && ai.allowsInsights && !paragraphs.isEmpty {
                        if let error = ai.insightErrors[id] {
                            Text(error).font(.caption).foregroundStyle(Color.journalDanger)
                        }
                        if stored == nil {
                            JournalButton(label: daily ? "现在生成今日回顾" : "现在生成", primary: true) {
                                Task { await ai.generateInsight(id: id, date: date, paragraphs: paragraphs, daily: daily, force: true) }
                            }
                        } else {
                            Button {
                                Task { await ai.generateInsight(id: id, date: date, paragraphs: paragraphs, daily: daily, force: true) }
                            } label: {
                                Label("重新生成", systemImage: "arrow.clockwise")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.journalMuted)
                                    .padding(.vertical, 7)
                                    .padding(.horizontal, 12)
                                    .background(Color.journalRaised.opacity(0.45), in: Capsule())
                                    .overlay(Capsule().strokeBorder(Color.journalLine.opacity(0.65), lineWidth: 0.75))
                            }
                            .buttonStyle(JournalPressStyle(pressedScale: 0.94, pressedOpacity: 0.8))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                }
            }

            if summary && !actions.isEmpty {
                actionItemsCard(actions)
            }
        }
    }

    private func actionItemsCard(_ items: [JournalActionItem]) -> some View {
        JournalCard {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    Capsule().fill(Color.journalSage).frame(width: 15, height: 3)
                    Text("待办事项")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.journalSage)
                    Spacer()
                    Text("\(items.filter { !$0.completed }.count) 未完成")
                        .font(.caption)
                        .foregroundStyle(Color.journalMuted)
                        .monospacedDigit()
                }
                if let reminderToast {
                    Text(reminderToast)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.journalGold)
                }
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    HStack(alignment: .top, spacing: 10) {
                        Button { ai.toggleActionItem(item.id) } label: {
                            Image(systemName: item.completed ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(item.completed ? Color.journalConnected : Color.journalGold)
                        }
                        .buttonStyle(.plain)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title)
                                .font(.subheadline.weight(.medium))
                                .strikethrough(item.completed)
                                .foregroundStyle(item.completed ? Color.journalMuted : Color.journalPaper)
                            if let hint = item.dueHint, !hint.isEmpty {
                                Text(hint)
                                    .font(.caption2)
                                    .foregroundStyle(Color.journalGold)
                            }
                        }
                        Spacer(minLength: 4)
                        Button {
                            Task {
                                do {
                                    try await ReminderExporter.addReminder(title: item.title, notes: item.quote)
                                    reminderToast = "已添加到 Apple 提醒事项：\(item.title.prefix(16))"
                                } catch {
                                    reminderToast = error.localizedDescription
                                }
                            }
                        } label: {
                            Image(systemName: "bell.badge.plus")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(Color.journalGold)
                                .frame(width: 32, height: 32)
                                .background(Color.journalGold.opacity(0.1), in: Circle())
                        }
                        .buttonStyle(JournalPressStyle(pressedScale: 0.9, pressedOpacity: 0.8))
                        .accessibilityLabel("加入系统提醒事项")
                    }
                    if index < items.count - 1 {
                        Divider().overlay(Color.journalLine.opacity(0.6))
                    }
                }
            }
        }
    }

    private func summaryContent(_ stored: JournalInsight) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            if let headline = stored.displayHeadline, !headline.isEmpty {
                Text(headline)
                    .font(.system(.title3, design: .serif, weight: .semibold))
                    .lineSpacing(4)
            }
            Text(stored.summary)
                .font(.body)
                .lineSpacing(6)
                .textSelection(.enabled)
            if daily, let background = stored.backgroundSummary, !background.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Label("背景声音", systemImage: "waveform")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.journalSage)
                    Text(background)
                        .font(.caption)
                        .foregroundStyle(Color.journalMuted)
                        .lineSpacing(3)
                }
                .padding(.top, 2)
            }
            if daily && !stored.highlights.isEmpty {
                Divider().overlay(Color.journalLine)
                Text("当天重点")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.journalGold)
                ForEach(Array(stored.highlights.enumerated()), id: \.offset) { index, point in
                    highlightRow(point, index: index)
                    if index < stored.highlights.count - 1 {
                        Divider().overlay(Color.journalLine.opacity(0.7)).padding(.leading, 29)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func highlightContent(_ stored: JournalInsight) -> some View {
        if stored.highlights.isEmpty {
            Text("转录里暂时没有可单独回看的重点。")
                .font(.subheadline)
                .foregroundStyle(Color.journalMuted)
        } else {
            ForEach(Array(stored.highlights.enumerated()), id: \.offset) { index, point in
                highlightRow(point, index: index)
                if index < stored.highlights.count - 1 {
                    Divider().overlay(Color.journalLine.opacity(0.7)).padding(.leading, 29)
                }
            }
        }
    }

    private func highlightRow(_ point: JournalHighlight, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 9) {
                Text("\(index + 1)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color.journalGold)
                    .frame(width: 20, height: 20)
                    .background(Color.journalGold.opacity(0.13), in: Circle())
                Text(point.text)
                    .font(.subheadline.weight(.semibold))
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let detail = point.detail, !detail.isEmpty {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(Color.journalMuted)
                    .lineSpacing(3)
                    .padding(.leading, 29)
            }
            if let quote = point.quote, !quote.isEmpty {
                Text("“\(quote)”")
                    .font(.caption)
                    .foregroundStyle(Color.journalFaint)
                    .lineSpacing(2)
                    .lineLimit(3)
                    .padding(.leading, 29)
            }
            if let onPlay, let sourceID = point.sourceID,
               let source = paragraphs.first(where: { $0.id == sourceID }) {
                Button { onPlay(source) } label: {
                    Label("\(journalDate(source.date, "clock")) · 回听原话", systemImage: "play.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.journalGold)
                }
                .buttonStyle(JournalPressStyle(pressedScale: 0.94, pressedOpacity: 0.8))
                .padding(.leading, 29)
            }
        }
        .padding(.vertical, 5)
    }

    private var localExcerpts: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("本地摘录", systemImage: "text.quote")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.journalMuted)
            ForEach(paragraphs.prefix(summary ? 3 : 5)) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(journalDate(row.date, "clock"))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.journalGold)
                    Text(row.text)
                        .font(.subheadline)
                        .lineSpacing(3)
                }
            }
        }
    }
}
