import Foundation
import NotionWriterCore

/// One atomic file per destination. A single pre-tab draft is also a valid file.
struct DraftTabs: Codable {
    static let count = 10

    struct Tab: Codable, Identifiable, Equatable {
        let id: UUID
        var draft: Draft
        // Missing in v1.6 and earlier. Keep presentation out of Notion and send history.
        var propertiesExpanded: Bool?

        init(_ draft: Draft = Draft()) {
            id = UUID()
            self.draft = draft
        }
    }

    var tabs: [Tab]
    var overflow: [Tab] = []
    var vacant: [Int] {
        tabs.indices.filter { tabs[$0].draft.isEmpty && !tabs[$0].draft.submissionPending }
    }
    var selection: Int
    var current: Draft {
        get { tabs[selection].draft }
        set { tabs[selection].draft = newValue }
    }

    init() {
        tabs = (0..<Self.count).map { _ in Tab() }
        selection = 0
    }

    private enum CodingKeys: String, CodingKey { case tabs, selection, overflow }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.tabs) {
            tabs = try container.decode([Tab].self, forKey: .tabs)
            selection = try container.decode(Int.self, forKey: .selection)
            overflow = try container.decodeIfPresent([Tab].self, forKey: .overflow) ?? []
            let all = tabs + overflow
            guard tabs.indices.contains(selection), Set(all.map(\.id)).count == all.count else {
                throw WriterError.validation("下書きのタブ情報を読み取れません。")
            }
        } else {
            tabs = [Tab(try Draft(from: decoder))]
            selection = 0
        }
        // Keep the selected legacy draft visible even when it was beyond slot ten.
        if selection >= Self.count {
            let target = vacant.first(where: { $0 < Self.count }) ?? Self.count - 1
            tabs.swapAt(target, selection)
            selection = target
        }
        if tabs.count > Self.count {
            let extra = tabs.dropFirst(Self.count).filter { !$0.draft.isEmpty || $0.draft.submissionPending }
            overflow.insert(contentsOf: extra, at: 0)
            tabs.removeLast(tabs.count - Self.count)
        }
        while tabs.count < Self.count { tabs.append(Tab()) }
    }
}
