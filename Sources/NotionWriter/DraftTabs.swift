import Foundation
import NotionWriterCore

/// One atomic file per destination. A single pre-tab draft is also a valid file.
struct DraftTabs: Codable {
    struct Tab: Codable, Identifiable {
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
    var selection: Int
    var current: Draft {
        get { tabs[selection].draft }
        set { tabs[selection].draft = newValue }
    }

    init() {
        tabs = [Tab()]
        selection = 0
    }

    private enum CodingKeys: String, CodingKey { case tabs, selection }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.tabs) {
            tabs = try container.decode([Tab].self, forKey: .tabs)
            selection = try container.decode(Int.self, forKey: .selection)
            guard tabs.indices.contains(selection), Set(tabs.map(\.id)).count == tabs.count else {
                throw WriterError.validation("下書きのタブ情報を読み取れません。")
            }
        } else {
            tabs = [Tab(try Draft(from: decoder))]
            selection = 0
        }
    }

    mutating func append(_ draft: Draft) {
        selection = tabs.count
        tabs.append(Tab(draft))
    }

    mutating func remove(_ index: Int) {
        tabs.remove(at: index)
        if tabs.isEmpty { tabs.append(Tab()) }
        if index < selection || selection == tabs.count { selection -= 1 }
    }
}
