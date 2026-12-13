import Foundation

public struct JournalMessage: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let isQuestion: Bool
    public let text: String

    public init(isQuestion: Bool, text: String) {
        id = UUID()
        self.isQuestion = isQuestion
        self.text = text
    }
}

public struct JournalConversation: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let dateScope: Date?
    public var updatedAt: Date
    public var messages: [JournalMessage]
    public var titleOverride: String?

    public init(dateScope: Date?, titleOverride: String? = nil) {
        id = UUID()
        self.dateScope = dateScope
        updatedAt = Date()
        messages = []
        self.titleOverride = titleOverride
    }

    public var title: String {
        if let override = titleOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return override
        }
        return messages.first(where: \.isQuestion)?.text ?? "新对话"
    }
}

public struct JournalHighlight: Codable, Equatable, Sendable {
    public let text: String
    public let paragraph: Int
    public let sourceID: String?
    public let detail: String?
    public let quote: String?
    public let kind: String?

    public init(text: String, paragraph: Int, sourceID: String? = nil, detail: String? = nil,
                quote: String? = nil, kind: String? = nil) {
        self.text = text
        self.paragraph = paragraph
        self.sourceID = sourceID
        self.detail = detail
        self.quote = quote
        self.kind = kind
    }
}

public struct JournalInsightAction: Codable, Equatable, Sendable {
    public var title: String
    public var dueHint: String?
    public var paragraph: Int?
    public var quote: String?

    public init(title: String, dueHint: String? = nil, paragraph: Int? = nil, quote: String? = nil) {
        self.title = title
        self.dueHint = dueHint
        self.paragraph = paragraph
        self.quote = quote
    }
}

public struct JournalActionItem: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var dueHint: String?
    public var completed: Bool
    public var dayKey: String
    public var sourceID: String?
    public var quote: String?
    public var createdAt: Date

    public init(id: UUID = UUID(), title: String, dueHint: String? = nil, completed: Bool = false,
                dayKey: String, sourceID: String? = nil, quote: String? = nil, createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.dueHint = dueHint
        self.completed = completed
        self.dayKey = dayKey
        self.sourceID = sourceID
        self.quote = quote
        self.createdAt = createdAt
    }
}

public struct JournalInsight: Codable, Equatable, Sendable {
    public let fingerprint: String
    public let summary: String
    public let headline: String?
    public let personalSummary: String?
    public let backgroundSummary: String?
    public let highlights: [JournalHighlight]
    public var actionItems: [JournalInsightAction]?
    public let updatedAt: Date
    public var displayHeadline: String? {
        if highlights.count == 1, let point = highlights.first, point.quote != nil {
            return point.text
        }
        return headline
    }

    public init(fingerprint: String, summary: String, highlights: [JournalHighlight], headline: String? = nil,
                personalSummary: String? = nil, backgroundSummary: String? = nil,
                actionItems: [JournalInsightAction]? = nil) {
        self.fingerprint = fingerprint
        self.summary = summary
        self.headline = headline
        self.personalSummary = personalSummary
        self.backgroundSummary = backgroundSummary
        self.highlights = highlights
        self.actionItems = actionItems
        updatedAt = Date()
    }
}

public struct AIJournalArchive: Codable, Equatable, Sendable {
    public var conversations: [JournalConversation] = []
    public var selectedConversation: UUID?
    public var insights: [String: JournalInsight] = [:]
    public var actionItems: [JournalActionItem] = []

    private enum CodingKeys: String, CodingKey {
        case conversations, selectedConversation, insights, actionItems
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        conversations = try container.decodeIfPresent([JournalConversation].self, forKey: .conversations) ?? []
        selectedConversation = try container.decodeIfPresent(UUID.self, forKey: .selectedConversation)
        insights = try container.decodeIfPresent([String: JournalInsight].self, forKey: .insights) ?? [:]
        actionItems = try container.decodeIfPresent([JournalActionItem].self, forKey: .actionItems) ?? []
    }

    public mutating func upsert(_ thread: JournalConversation) {
        if let index = conversations.firstIndex(where: { $0.id == thread.id }) {
            conversations[index] = thread
        } else {
            conversations.append(thread)
        }
    }

    public mutating func deleteConversation(id: UUID) {
        conversations.removeAll { $0.id == id }
        if selectedConversation == id {
            selectedConversation = conversations.max(by: { $0.updatedAt < $1.updatedAt })?.id
        }
    }

    public mutating func toggleActionItem(id: UUID) {
        guard let index = actionItems.firstIndex(where: { $0.id == id }) else { return }
        actionItems[index].completed.toggle()
    }

    public mutating func deleteActionItem(id: UUID) {
        actionItems.removeAll { $0.id == id }
    }

    public static func load(from url: URL) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(self)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }
}
