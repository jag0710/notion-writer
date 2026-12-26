import Foundation
import NotionWriterCore

struct Transcript: Sendable {
    struct Turn: Sendable {
        let speaker: String
        let markdown: String

        var formattedMarkdown: String {
            let text = speaker == "user" ? markdown : TranscriptFormatting.assistantMarkdown(markdown)
            return text.replacingOccurrences(of: #"!\[[^\]\n]*\]\((?:[^()\n]|\([^()\n]*\))*\)"#, with: "", options: .regularExpression)
        }

        var heading: String? {
            switch speaker {
            case "text": return nil
            case "user": return "あなた"
            case "assistant": return "ChatGPT"
            case "model": return "Google AI Studio"
            case "claude": return "Claude"
            case "gemini": return "Gemini"
            default: return "AI"
            }
        }

    }

    let turns: [Turn]
    let title: String?
    let isGoogleSearch: Bool

    init(turns: [Turn], title: String? = nil, isGoogleSearch: Bool = false) {
        self.turns = turns
        self.title = title
        self.isGoogleSearch = isGoogleSearch
    }

    func suggestedTitle(from blocks: [[String: Any]]) -> String {
        if let title = title?.webText { return Self.limitTitle(title) }
        let speakerLabels = Set(turns.compactMap(\.heading))
        for block in blocks {
            guard let type = block["type"] as? String, type != "code",
                  let content = block[type] as? [String: Any],
                  let runs = content["rich_text"] as? [[String: Any]] else { continue }
            let text = runs.compactMap { ($0["text"] as? [String: Any])?["content"] as? String }.joined()
            for line in text.split(whereSeparator: \.isNewline) {
                if let lead = String(line).webText, !speakerLabels.contains(lead) {
                    return Self.limitTitle(lead)
                }
            }
        }
        return "取り込んだ文章"
    }

    private static func limitTitle(_ text: String) -> String {
        let prefix = String(text.prefix(80))
        return prefix == text ? prefix : prefix + "…"
    }

    // A distinct intermediate marker keeps a genuine heading such as “AI”
    // from being mistaken for a speaker if a turn has only an image or URL.
    static func speaker(_ name: String) -> [String: Any] {
        WebClip.block("speaker", runs: WebClip.textRuns(name, link: nil))
    }

    func blocks() throws -> [[String: Any]] {
        try turns.flatMap { turn in
            let body = try MarkdownBody.blocks(turn.formattedMarkdown)
            guard let heading = turn.heading, !body.isEmpty else { return body }
            return [Self.speaker(heading)] + body
        }
    }
}
