import SwiftUI
import UIKit

extension Color {
    static let journalInk = adaptive(0xF5F2EA, 0x101713)
    static let journalCard = adaptive(0xFFFCF6, 0x1A241E)
    static let journalRaised = adaptive(0xEDEAE0, 0x242E27)
    static let journalPaper = adaptive(0x222C24, 0xF3F0E8)
    static let journalMuted = adaptive(0x49564A, 0xA7AFA8)
    static let journalFaint = adaptive(0x5C6A60, 0x87938A)
    static let journalGold = adaptive(0x9A6D14, 0xD8B56B)
    static let journalGoldFill = adaptive(0xCFA34A, 0xD8B56B)
    static let journalGoldFillLight = adaptive(0xE2BF71, 0xE6C882)
    static let journalSelection = adaptive(0xCFA34A, 0xD8B56B)
    static let journalOnGold = journal(0x161B13)
    static let journalSage = adaptive(0x335E48, 0x9CB8A7)
    static let journalDanger = adaptive(0x9F4547, 0xE38C8C)
    static let journalLine = adaptive(0xD5D8CC, 0x2B342F)
    static let journalConnected = adaptive(0x236642, 0x84D3A1)
    static let journalDisconnected = adaptive(0xAD383A, 0xFFA3A0)
    static let journalDeep = adaptive(0x1C2C23, 0x15231B)
    static let journalDeepRaised = adaptive(0x263B2E, 0x1B2C21)
    static let journalOnDeep = journal(0xF6F1E5)
    static let journalOnDeepMuted = journal(0xB9C6BA)
    static let journalGoldLight = adaptive(0xB58A3F, 0xE3C27B)
    static let journalHairline = Color.white.opacity(0.11)
    static let journalShadow = Color.black

    static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static func journal(_ value: UInt32) -> Color {
        Color(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255,
              blue: Double(value & 255) / 255)
    }
}

struct JournalBackground: View {
    var body: some View {
        LinearGradient(stops: [.init(color: .adaptive(0xFAF7EE, 0x141F18), location: 0),
                               .init(color: .journalInk, location: 0.4),
                               .init(color: .adaptive(0xEEEFE5, 0x0D120F), location: 1)],
                       startPoint: .top, endPoint: .bottom)
        .overlay(alignment: .top) {
            RadialGradient(colors: [.adaptive(0xC7D6B6, 0x4F6B58).opacity(0.21), .clear],
                           center: .topTrailing, startRadius: 0, endRadius: 420)
                .frame(height: 330)
        }
        .ignoresSafeArea()
    }
}

enum JournalDeviceActivity {
    case disconnected, connected, recording

    init(_ state: SyncState) {
        if !state.connected { self = .disconnected }
        else if state.status?.recording == true { self = .recording }
        else { self = .connected }
    }

    var title: String {
        switch self {
        case .disconnected: return "未连接"
        case .connected: return "已连接"
        case .recording: return "录音中"
        }
    }

    var color: Color { self == .disconnected ? .journalDisconnected : .journalConnected }
}

struct JournalDeviceSignal: View {
    let activity: JournalDeviceActivity
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if activity == .recording {
                TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduceMotion)) { frame in
                    let time = reduceMotion ? 0 : frame.date.timeIntervalSinceReferenceDate
                    HStack(spacing: 2) {
                        ForEach(0..<4) { bar in
                            Capsule().frame(width: 2, height: 5 + 8 * abs(sin(time * 4 + Double(bar) * 1.2)))
                        }
                    }
                }
            } else {
                Image(systemName: activity == .connected ? "checkmark.circle.fill" : "circle.dashed")
                    .font(.system(size: 14, weight: .semibold))
            }
        }
        .frame(width: 16, height: 16)
        .foregroundStyle(activity.color)
        .accessibilityHidden(true)
    }
}

struct JournalHeader<Actions: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                Text(title)
                    .font(.system(size: 39, weight: .regular, design: .serif))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 6)
                actions
            }
            Text(subtitle).font(.subheadline).foregroundStyle(Color.journalMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 20)
    }
}

struct JournalPageHeader: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let eyebrow: String
    var action: (() -> Void)?
    var actionIcon = "arrow.clockwise"
    var actionLabel = "刷新"

    var body: some View {
        HStack(spacing: 12) {
            JournalIcon("arrow.left", label: "返回") { dismiss() }
            VStack(alignment: .leading, spacing: 4) {
                Text(eyebrow).font(.caption.weight(.medium)).tracking(1.2).foregroundStyle(Color.journalFaint)
                Text(title).font(.system(.title2, weight: .semibold)).accessibilityAddTraits(.isHeader)
            }
            Spacer()
            if let action { JournalIcon(actionIcon, label: actionLabel, tint: .journalGold, action: action) }
        }.padding(.top, 12).padding(.bottom, 6)
    }
}

struct JournalIcon: View {
    let icon: String
    let label: String
    let tint: Color
    let action: () -> Void

    init(_ icon: String, label: String, tint: Color = .journalPaper, action: @escaping () -> Void) {
        self.icon = icon
        self.label = label
        self.tint = tint
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .background(Color.journalCard, in: Circle())
                .overlay(Circle().strokeBorder(Color.journalLine.opacity(0.6), lineWidth: 0.75))
        }
        .buttonStyle(JournalPressStyle(pressedScale: 0.93, pressedOpacity: 0.82))
        .foregroundStyle(tint)
        .accessibilityLabel(label)
    }
}

struct JournalCard<Content: View>: View {
    var color: Color = .journalCard
    var inset: CGFloat = 16
    var radius: CGFloat = 23
    var border: Color = .journalLine.opacity(0.55)
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.padding(inset).frame(maxWidth: .infinity, alignment: .leading)
            .background(color, in: shape)
            .overlay(shape.strokeBorder(border, lineWidth: 0.75))
    }
}

struct JournalPressStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.985
    var pressedOpacity: Double = 0.9
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1)
            .opacity(configuration.isPressed ? pressedOpacity : 1)
            .animation(reduceMotion ? nil : .snappy(duration: 0.16, extraBounce: 0), value: configuration.isPressed)
    }
}

struct JournalSectionHeader: View {
    let title: String
    var detail: String?
    var accent: Color = .journalGold

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Capsule().fill(accent).frame(width: 15, height: 3)
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.journalPaper)
            Spacer()
            if let detail {
                Text(detail).font(.caption).foregroundStyle(Color.journalMuted).monospacedDigit()
            }
        }
        .padding(.top, 10)
    }
}

struct JournalButton: View {
    let label: String
    var primary = false
    var action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Text(label).font(.subheadline.weight(.semibold)).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 46)
                .foregroundStyle(primary ? Color.journalOnGold : Color.journalPaper)
                .background {
                    if primary {
                        LinearGradient(colors: [Color.journalGoldFillLight, Color.journalGoldFill],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    } else {
                        Color.journalCard.opacity(0.65)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(primary ? Color.white.opacity(0.22) : Color.journalLine.opacity(0.85), lineWidth: 0.75))
                .opacity(isEnabled ? 1 : 0.42)
        }
        .buttonStyle(JournalPressStyle(pressedScale: 0.975, pressedOpacity: 0.86))
    }
}

struct JournalLinkRow: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.journalGold).frame(width: 25)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.journalPaper)
                Text(subtitle).font(.caption).foregroundStyle(Color.journalMuted)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Color.journalFaint)
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }
}

struct JournalEmpty: View {
    let title: String
    let details: String
    var icon = "waveform"
    var body: some View {
        JournalCard {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: icon).foregroundStyle(Color.journalGold).font(.title2)
                Text(title).font(.title2).accessibilityAddTraits(.isHeader)
                Text(details).font(.subheadline).foregroundStyle(Color.journalMuted).lineSpacing(4)
            }
        }
    }
}

struct JournalBadge: View {
    let title: String
    var color: Color = .journalMuted
    var body: some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(color)
            .padding(.vertical, 5).padding(.horizontal, 9)
            .background(color.opacity(0.12), in: Capsule())
            .overlay(Capsule().strokeBorder(color.opacity(0.18), lineWidth: 0.75))
    }
}

struct JournalScroll<Content: View>: View {
    var bottomInset: CGFloat = 36
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) { content }
                .padding(.horizontal, 20).padding(.bottom, bottomInset)
        }.scrollIndicators(.hidden)
    }
}

/// Provides an unobtrusive left-edge swipe-to-go-back gesture without mutating UIKit's
/// `UINavigationController` delegate (preserving iOS 26+ Liquid Glass tab bar transitions).
struct JournalSwipeBackModifier: ViewModifier {
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 24, coordinateSpace: .local)
                .onEnded { value in
                    let startsAtEdge = value.startLocation.x < 32
                    let movedRight = value.translation.width > 72
                    let mostlyHorizontal = abs(value.translation.width) > abs(value.translation.height) * 1.4
                    if startsAtEdge && movedRight && mostlyHorizontal {
                        dismiss()
                    }
                }
        )
    }
}

extension View {
    func journalSwipeBack() -> some View {
        modifier(JournalSwipeBackModifier())
    }
}

func journalByteSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
}

func journalDate(_ date: Date, _ pattern: String) -> String {
    date.formatted(Date.VerbatimFormatStyle(format: journalFormat(pattern),
                                            locale: Locale(identifier: "zh_CN"), timeZone: .current,
                                            calendar: .current))
}

private func journalFormat(_ pattern: String) -> Date.FormatString {
    switch pattern {
    case "day": return "\(year: .defaultDigits)年\(month: .defaultDigits)月\(day: .defaultDigits)日"
    case "month": return "\(year: .defaultDigits)年\(month: .defaultDigits)月"
    case "chip": return "\(month: .defaultDigits)/\(day: .defaultDigits)"
    case "weekday": return "\(month: .defaultDigits)月\(day: .defaultDigits)日 · \(weekday: .abbreviated)"
    case "weekdayOnly": return "\(weekday: .wide)"
    case "weekdayShort": return "\(weekday: .abbreviated)"
    case "clock": return "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)"
    default: return "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)"
    }
}

func journalDuration(_ seconds: TimeInterval) -> String {
    if seconds >= 60 {
        let whole = Int(seconds.rounded(.down))
        return "\(whole / 60)分\(whole % 60)秒"
    }
    return seconds.formatted(.number.precision(.fractionLength(0...1))) + "秒"
}

func journalShortDuration(_ seconds: TimeInterval) -> String {
    let positive = max(0, seconds)
    if positive > 0, positive < 1 {
        return positive.formatted(.number.precision(.fractionLength(1))) + "秒"
    }
    let whole = Int(positive.rounded(.down))
    if whole >= 3_600 {
        let hours = whole / 3_600
        let minutes = (whole % 3_600) / 60
        return minutes == 0 ? "\(hours)小时" : "\(hours)小时\(minutes)分"
    }
    if whole >= 60 {
        let minutes = whole / 60
        let rest = whole % 60
        return rest == 0 ? "\(minutes)分钟" : "\(minutes)分\(rest)秒"
    }
    return "\(whole)秒"
}

func journalClock(_ seconds: TimeInterval) -> String {
    let whole = max(0, Int(seconds.rounded(.down)))
    let hours = whole / 3_600
    let minutes = (whole % 3_600) / 60
    let rest = whole % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, rest)
    }
    return String(format: "%02d:%02d", minutes, rest)
}
