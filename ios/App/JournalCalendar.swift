import SwiftUI

struct JournalCalendar: View {
    let recorded: Set<Date>
    let selected: Date?
    let choose: (Date) -> Void
    @State private var month: Date
    private let calendar = Calendar.current

    init(recorded: Set<Date>, selected: Date?, choose: @escaping (Date) -> Void) {
        self.recorded = recorded
        self.selected = selected
        self.choose = choose
        let date = selected ?? Date()
        _month = State(initialValue: Calendar.current.dateInterval(of: .month, for: date)?.start ?? date)
    }

    private var today: Date { calendar.startOfDay(for: Date()) }
    private var currentMonthStart: Date { calendar.dateInterval(of: .month, for: today)?.start ?? today }

    var body: some View {
        let weekdays = ["日", "一", "二", "三", "四", "五", "六"]
        let count = calendar.range(of: .day, in: .month, for: month)?.count ?? 0
        let start = calendar.component(.weekday, from: month) - 1
        let isCurrentMonth = calendar.isDate(month, equalTo: today, toGranularity: .month)
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                Text(journalDate(month, "month"))
                    .font(.system(.headline, design: .serif, weight: .semibold))
                Spacer()
                if !isCurrentMonth {
                    Button("今天") {
                        withAnimation(.snappy(duration: 0.25)) { month = currentMonthStart }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.journalGold)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.journalGold.opacity(0.12), in: Capsule())
                }
                JournalIcon("chevron.left", label: "上个月") { step(-1) }
                JournalIcon("chevron.right", label: "下个月") { step(1) }
                    .disabled(month >= currentMonthStart)
                    .opacity(month >= currentMonthStart ? 0.35 : 1)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 7), spacing: 7) {
                ForEach(weekdays, id: \.self) {
                    Text($0).font(.caption.weight(.medium)).foregroundStyle(Color.journalFaint)
                }
                ForEach(0..<(start + count), id: \.self) { index in
                    if index < start {
                        Color.clear.frame(height: 41)
                    } else if let date = calendar.date(byAdding: .day, value: index - start, to: month) {
                        day(date)
                    }
                }
            }
            HStack(spacing: 14) {
                Label("有录音", systemImage: "circle.fill")
                    .font(.caption)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color.journalGold, Color.journalMuted)
                Spacer()
                Text("共 \(recorded.count) 天留声")
                    .font(.caption)
                    .foregroundStyle(Color.journalFaint)
                    .monospacedDigit()
            }
        }
        .sensoryFeedback(.selection, trigger: month)
    }

    private func day(_ value: Date) -> some View {
        let date = calendar.startOfDay(for: value)
        let isFuture = date > today
        let isToday = calendar.isDateInToday(date)
        let marked = recorded.contains(date)
        let active = selected.map { calendar.isDate($0, inSameDayAs: date) } ?? false
        return Button { choose(date) } label: {
            VStack(spacing: 3) {
                Text(String(calendar.component(.day, from: date)))
                    .font(.subheadline.weight(active || isToday ? .semibold : .medium))
                    .monospacedDigit()
                Circle()
                    .fill(marked ? (active ? Color.journalOnGold : Color.journalGold) : .clear)
                    .frame(width: 4, height: 4)
            }
            .frame(maxWidth: .infinity, minHeight: 41)
            .background(active ? Color.journalGoldFill : .clear,
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay {
                if isToday && !active {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.journalGold.opacity(0.65), lineWidth: 1.2)
                }
            }
            .foregroundStyle(active ? Color.journalOnGold : (isFuture ? Color.journalFaint.opacity(0.35) : Color.journalPaper))
        }
        .buttonStyle(JournalPressStyle(pressedScale: 0.92, pressedOpacity: 0.8))
        .disabled(isFuture)
        .accessibilityLabel(journalDate(date, "day") + (marked ? "，有录音" : ""))
    }

    private func step(_ amount: Int) {
        if let next = calendar.date(byAdding: .month, value: amount, to: month) {
            withAnimation(.snappy(duration: 0.22)) { month = next }
        }
    }
}

func relativeJournalDay(_ date: Date, calendar: Calendar = .current) -> String? {
    let today = calendar.startOfDay(for: Date())
    let start = calendar.startOfDay(for: date)
    switch calendar.dateComponents([.day], from: start, to: today).day {
    case 0: return "今天"
    case 1: return "昨天"
    case 2: return "前天"
    default: return nil
    }
}
