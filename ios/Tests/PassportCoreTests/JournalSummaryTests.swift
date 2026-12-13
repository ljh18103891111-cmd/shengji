import Foundation
import XCTest
@testable import PassportCore

final class JournalSummaryTests: XCTestCase {
    func testLongSummaryEvidenceIncludesTailWithoutReordering() {
        let lines = (0..<200).map { "\($0) " + String(repeating: "前", count: 100) } + ["最后一条已确认的安排"]
        let batches = JournalSummaryEvidence.batches(lines)

        XCTAssertGreaterThan(batches.count, 1)
        XCTAssertEqual(batches.flatMap { lines[$0] }, lines)
        XCTAssertTrue(batches.allSatisfy { lines[$0].joined(separator: "\n").count <= 18_000 })
    }

    func testQuoteRepairsWrongSourceAndRejectsUnsupportedHighlights() {
        let lines = ["有一段超市解说。", "我现在去吃馄饨。", "有人收款二十五元。"]
        let available: Set<Int> = [1, 2, 3]
        let text: (Int) -> String = { lines[$0 - 1] }

        XCTAssertEqual(JournalSummaryEvidence.sourceNumber(for: "现在去吃，馄饨", suggested: 1,
                                                           available: available, text: text), 2)
        XCTAssertNil(JournalSummaryEvidence.sourceNumber(for: "馄饨已经买好了", suggested: 2,
                                                        available: available, text: text))
        XCTAssertNil(JournalSummaryEvidence.sourceNumber(for: "我现在去吃馄饨", suggested: 2,
                                                        available: [1, 3], text: text))
    }

    func testPreviouslySavedSummaryStillDecodes() throws {
        let data = Data(#"{"fingerprint":"existing","summary":"已存总结","highlights":[{"text":"旧重点","paragraph":1,"sourceID":"old/1"}],"updatedAt":0}"#.utf8)
        let insight = try JSONDecoder().decode(JournalInsight.self, from: data)

        XCTAssertEqual(insight.summary, "已存总结")
        XCTAssertNil(insight.headline)
        XCTAssertEqual(insight.highlights.first?.sourceID, "old/1")
        XCTAssertNil(insight.highlights.first?.detail)
        XCTAssertNil(insight.actionItems)
    }

    func testLegacyJournalArchiveDecodesCleanlyWithoutActionItemsOrTitleOverride() throws {
        let convID = UUID()
        let json = """
        {
          "conversations": [
            {
              "id": "\(convID.uuidString)",
              "dateScope": null,
              "updatedAt": 0,
              "messages": [
                {"id": "\(UUID().uuidString)", "isQuestion": true, "text": "今天有什么安排？"}
              ]
            }
          ],
          "selectedConversation": "\(convID.uuidString)",
          "insights": {
            "2026-12-03": {
              "fingerprint": "fp1",
              "summary": "旧版日记总结",
              "highlights": [],
              "updatedAt": 0
            }
          }
        }
        """
        let archive = try JSONDecoder().decode(AIJournalArchive.self, from: Data(json.utf8))
        XCTAssertEqual(archive.actionItems, [])
        XCTAssertEqual(archive.conversations.count, 1)
        XCTAssertNil(archive.conversations[0].titleOverride)
        XCTAssertEqual(archive.conversations[0].title, "今天有什么安排？")
        XCTAssertNil(archive.insights["2026-12-03"]?.actionItems)
    }

    func testJournalArchiveActionItemsTitleOverrideAndMutations() throws {
        var archive = AIJournalArchive()
        var first = JournalConversation(dateScope: nil)
        first.messages.append(JournalMessage(isQuestion: true, text: "原始问题标题"))
        first.updatedAt = Date(timeIntervalSince1970: 100)
        XCTAssertEqual(first.title, "原始问题标题")

        first.titleOverride = "   "
        XCTAssertEqual(first.title, "原始问题标题")
        first.titleOverride = "自定义对话标题"
        XCTAssertEqual(first.title, "自定义对话标题")

        var second = JournalConversation(dateScope: nil, titleOverride: "第二段对话")
        second.updatedAt = Date(timeIntervalSince1970: 200)

        archive.upsert(first)
        archive.upsert(second)
        archive.selectedConversation = second.id

        let action = JournalActionItem(title: "明天交周报", dueHint: "明早十点",
                                       dayKey: "2026-12-03", sourceID: "dev/1", quote: "记得交周报")
        archive.actionItems.append(action)

        let insight = JournalInsight(
            fingerprint: "fp2",
            summary: "带待办的总结",
            highlights: [],
            actionItems: [JournalInsightAction(title: "明天交周报", dueHint: "明早十点", paragraph: 2, quote: "记得交周报")]
        )
        archive.insights["2026-12-03"] = insight

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("AIJournal.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        try archive.save(to: url)
        var loaded = try AIJournalArchive.load(from: url)
        XCTAssertEqual(loaded, archive)
        XCTAssertEqual(loaded.conversations.first(where: { $0.id == first.id })?.title, "自定义对话标题")
        XCTAssertEqual(loaded.insights["2026-12-03"]?.actionItems?.first?.title, "明天交周报")

        loaded.toggleActionItem(id: action.id)
        XCTAssertEqual(loaded.actionItems.first?.completed, true)
        loaded.toggleActionItem(id: action.id)
        XCTAssertEqual(loaded.actionItems.first?.completed, false)

        loaded.deleteActionItem(id: action.id)
        XCTAssertTrue(loaded.actionItems.isEmpty)

        loaded.deleteConversation(id: second.id)
        XCTAssertEqual(loaded.conversations.map(\.id), [first.id])
        XCTAssertEqual(loaded.selectedConversation, first.id)

        loaded.deleteConversation(id: first.id)
        XCTAssertTrue(loaded.conversations.isEmpty)
        XCTAssertNil(loaded.selectedConversation)
    }
}
