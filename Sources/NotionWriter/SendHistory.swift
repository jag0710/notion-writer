import Foundation
import NotionWriterCore

struct SendRecord: Codable, Equatable, Identifiable {
    static let filename = "send-history"
    static let defaultLimit = 5
    static let limits = [5, 10, 20, 50, 100]

    enum Result: String, Codable {
        case failed, uncertain, sent, cleared, closed

        var label: String {
            switch self {
            case .failed: return "未送信"
            case .uncertain: return "結果を要確認"
            case .sent: return "送信済み"
            case .cleared: return "クリア"
            case .closed: return "タブを閉じた"
            }
        }
    }

    let id: UUID
    let destination: NotionDestination?
    var destinationName: String { destination?.name ?? "未接続" }
    var isLocalCopy: Bool { result == .cleared || result == .closed }
    var attemptedAt: Date
    var draft: Draft
    var result: Result
    var pageID: String?
    // One history entry per batch, independent of the history limit.
    var clearedTabs: [DraftTabs.Tab]?
    var clearedIndices: [Int] {
        guard let clearedTabs else { return [] }
        return clearedTabs.indices.filter { !clearedTabs[$0].draft.isEmpty }
    }

    var notionURL: URL? {
        guard let pageID, let uuid = UUID(uuidString: pageID) else { return nil }
        return URL(string: "https://www.notion.so/" + uuid.uuidString.replacingOccurrences(of: "-", with: ""))
    }

    static func load(from store: LocalStore, destination: NotionDestination?) throws -> [Self] {
        if let records = try store.read([Self].self, name: filename) { return records }
        guard let destination,
              let receipt = try? store.read(LegacyReceipt.self, name: "last-save-receipt"),
              receipt.dataSourceID == destination.dataSourceID,
              var draft = try? store.read(Draft.self, name: "last-saved-draft"),
              draft.pendingPageID == receipt.pageID else { return [] }
        let id = UUID()
        draft.submissionID = id
        draft.submissionPending = false
        draft.pendingPageID = nil
        return [Self(id: id, destination: destination, attemptedAt: receipt.savedAt, draft: draft,
                     result: .sent, pageID: receipt.pageID)]
    }

    private struct LegacyReceipt: Codable {
        let pageID: String
        let dataSourceID: String
        let savedAt: Date
    }
}

struct RecentPropertyInput: Codable, Equatable {
    static let filename = "recent-property-inputs"
    static let limit = 10

    var tags: [String: [String]]

    enum Mode { case add, replace }

    func applying(to current: [String: [String]], mode: Mode) -> [String: [String]] {
        var result = mode == .add ? current : [:]
        for (property, ids) in tags {
            var seen = Set(result[property] ?? [])
            result[property, default: []].append(contentsOf: ids.filter { seen.insert($0).inserted })
        }
        return result
    }

    // Order changes do not create another combination. Keep the newest chip order.
    static func unique(_ inputs: [Self]) -> [Self] {
        var seen = Set<[String: Set<String>]>()
        return Array(inputs.filter {
            !$0.tags.isEmpty && seen.insert($0.tags.mapValues { Set($0) }).inserted
        }.prefix(limit))
    }

    init(draft: Draft) {
        tags = draft.tags.filter { !$0.value.isEmpty }
    }

    func available(in schema: Schema) -> Self {
        var input = self
        input.tags = [:]
        for property in schema.tags {
            let optionIDs = Set(property.options.map(\.id))
            let selected = (tags[property.id] ?? []).filter { optionIDs.contains($0) }
            if !selected.isEmpty { input.tags[property.id] = selected }
        }
        return input
    }

    struct Summary: Equatable {
        let tags: [TagOption]

        var text: String { tags.map(\.name).joined(separator: "  ·  ") }
    }

    func summary(in schema: Schema) -> Summary {
        let options = schema.tags.flatMap { property in
            (tags[property.id] ?? []).compactMap { id in property.options.first { $0.id == id } }
        }
        return Summary(tags: options)
    }
}
