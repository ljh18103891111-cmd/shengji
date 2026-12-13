import SwiftUI

/// Renders assistant replies with clean inline Markdown (bold, italic, inline code, bullet lists)
/// and surfaces interactive time chips whenever the reply references timestamps present in the scope.
struct JournalMarkdownText: View {
    let text: String
    var paragraphs: [TranscriptParagraph] = []
    var onJumpToParagraph: ((TranscriptParagraph) -> Void)?

    var body: some View {
        let lines = text.components(separatedBy: .newlines)
        let cited = matchedParagraphs
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    Color.clear.frame(height: 2)
                } else if trimmed.hasPrefix("### ") {
                    inlineMarkdown(String(trimmed.dropFirst(4)))
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Color.journalPaper)
                        .padding(.top, 3)
                } else if trimmed.hasPrefix("## ") || trimmed.hasPrefix("# ") {
                    let clean = trimmed.replacingOccurrences(of: "^#+\\s*", with: "", options: .regularExpression)
                    inlineMarkdown(clean)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(Color.journalPaper)
                        .padding(.top, 4)
                } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                    HStack(alignment: .top, spacing: 7) {
                        Circle()
                            .fill(Color.journalGold)
                            .frame(width: 5, height: 5)
                            .padding(.top, 7)
                        inlineMarkdown(String(trimmed.dropFirst(2)))
                            .font(.subheadline)
                            .lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    inlineMarkdown(trimmed)
                        .font(.subheadline)
                        .lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !cited.isEmpty, let onJumpToParagraph {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(cited) { paragraph in
                            Button { onJumpToParagraph(paragraph) } label: {
                                Label(journalDate(paragraph.date, "clock") + " 原音", systemImage: "play.fill")
                                    .font(.caption2.weight(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(Color.journalGold)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(Color.journalGold.opacity(0.12), in: Capsule())
                                    .overlay(Capsule().strokeBorder(Color.journalGold.opacity(0.22), lineWidth: 0.75))
                            }
                            .buttonStyle(JournalPressStyle(pressedScale: 0.94, pressedOpacity: 0.8))
                        }
                    }
                }
                .padding(.top, 4)
            }
        }
        .textSelection(.enabled)
    }

    private func inlineMarkdown(_ raw: String) -> Text {
        if let attributed = try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return Text(attributed)
        }
        return Text(raw)
    }

    private var matchedParagraphs: [TranscriptParagraph] {
        guard !paragraphs.isEmpty, onJumpToParagraph != nil else { return [] }
        guard let regex = try? NSRegularExpression(pattern: #"\b([01]?\d|2[0-3]):([0-5]\d)(?::([0-5]\d))?\b"#) else {
            return []
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: nsRange)
        guard !matches.isEmpty else { return [] }

        let calendar = Calendar.current
        var seen: Set<String> = []
        var found: [TranscriptParagraph] = []
        for match in matches {
            guard let hRange = Range(match.range(at: 1), in: text),
                  let mRange = Range(match.range(at: 2), in: text),
                  let hour = Int(text[hRange]),
                  let minute = Int(text[mRange]) else { continue }
            let second: Int? = Range(match.range(at: 3), in: text).flatMap { Int(text[$0]) }
            let targetSeconds = hour * 3600 + minute * 60 + (second ?? 0)
            let best = paragraphs.min { lhs, rhs in
                let lComp = calendar.dateComponents([.hour, .minute, .second], from: lhs.date)
                let rComp = calendar.dateComponents([.hour, .minute, .second], from: rhs.date)
                let lSec = (lComp.hour ?? 0) * 3600 + (lComp.minute ?? 0) * 60 + (lComp.second ?? 0)
                let rSec = (rComp.hour ?? 0) * 3600 + (rComp.minute ?? 0) * 60 + (rComp.second ?? 0)
                return abs(lSec - targetSeconds) < abs(rSec - targetSeconds)
            }
            if let best {
                let comp = calendar.dateComponents([.hour, .minute, .second], from: best.date)
                let sec = (comp.hour ?? 0) * 3600 + (comp.minute ?? 0) * 60 + (comp.second ?? 0)
                let tolerance = second == nil ? 90 : 20
                if abs(sec - targetSeconds) <= tolerance, seen.insert(best.id).inserted {
                    found.append(best)
                    if found.count >= 6 { break }
                }
            }
        }
        return found
    }
}
