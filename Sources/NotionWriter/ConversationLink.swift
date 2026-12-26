import Foundation
import NotionWriterCore

enum ConversationLink: Equatable, Sendable {
    case chatGPTShared(String)
    case chatGPTPrivate(String)
    case aiStudio(String)
    case gemini(String)

    init(_ url: URL) throws {
        let invalid = WriterError.validation("ChatGPT、Gemini、Google AI Studioの対話URLを貼り付けてください。")
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil, parts.port == nil else {
            throw invalid
        }
        var path = parts.path.split(separator: "/")
        if ["gemini.google.com", "aistudio.google.com"].contains(parts.host?.lowercased()),
           path.count >= 3, path[0] == "u", Int(path[1]) != nil {
            path.removeFirst(2)
        }
        switch parts.host?.lowercased() {
        case "chatgpt.com", "chat.openai.com":
            if path.count == 4, path[0] == "g", path[2] == "c" { path.removeFirst(2) }
            guard path.count == 2, let uuid = UUID(uuidString: String(path[1])) else { throw invalid }
            let id = uuid.uuidString.lowercased()
            switch path[0] {
            case "share": self = .chatGPTShared(id)
            case "c": self = .chatGPTPrivate(id)
            default: throw invalid
            }
        case "gemini.google.com":
            guard path.count == 2, ["app", "share"].contains(path[0]),
                  path[1].range(of: #"^[A-Za-z0-9_-]{4,160}$"#, options: .regularExpression) != nil else { throw invalid }
            self = .gemini(path.joined(separator: "/"))
        case "aistudio.google.com":
            if path.count == 3, path[0] == "app" { path.removeFirst() }
            let id: String?
            if path.count == 2, path[0] == "prompts" {
                id = String(path[1])
            } else if path == ["app", "prompts"],
                      let state = parts.queryItems?.first(where: { $0.name == "state" })?.value,
                      let object = try? JSONSerialization.jsonObject(with: Data(state.utf8)) as? [String: Any],
                      let ids = object["ids"] as? [String], ids.count == 1 {
                id = ids.first
            } else {
                id = nil
            }
            guard let id, (id == "new_chat" || (10...160).contains(id.utf8.count)),
                  id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else { throw invalid }
            self = .aiStudio(id)
        default:
            throw invalid
        }
    }
}
