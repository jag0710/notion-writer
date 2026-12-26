import Foundation
import NotionWriterCore

enum ConversationImport {
    enum Source: Sendable {
        case url(URL)
        case safari(SafariConversation)
        case fullText(String, sourceURL: URL? = nil, html: String? = nil, base: URL? = nil)
        case prepared(Prepared)
    }

    struct Prepared: @unchecked Sendable {
        let blocks: [[String: Any]]
        let title: String
        let url: URL?
        var summary: String = ""
    }

    static func prepare(_ source: Source, loadChat: @Sendable (ConversationLink) async throws -> Transcript = { try await ChatShare.load($0) }) async throws -> Prepared {
        let transcript: Transcript
        let url: URL?
        var clipboardHTML: (String, URL?)?
        switch source {
        case .prepared(let result): return result
        case .safari(let capture):
            transcript = capture.transcript
            url = capture.url
        case .url(let original):
            let link = try ConversationLink(original)
            if case .aiStudio = link {
                throw WriterError.validation("ブラウザでGoogle AI Studioの対話を開き、「対話を取り込む」の貼り付け欄に貼り付けてください。")
            }
            transcript = try await loadChat(link)
            url = original
        case .fullText(let text, let sourceURL, let html, let base):
            guard text.utf8.count <= 10 * 1024 * 1024 else {
                throw WriterError.validation("貼り付ける内容を分けて、もう一度取り込んでください。")
            }
            if let html, let result = try GoogleAIMode.prepare(text: text, html: html, url: sourceURL) {
                return result
            }
            if let html, let chat = try FullTextFormatting.chatGPT(text: text, html: html) {
                transcript = chat
                url = sourceURL
                break
            }
            let role: String
            switch sourceURL.flatMap({ try? ConversationLink($0) }) {
            case .chatGPTPrivate, .chatGPTShared: role = "assistant"
            case .aiStudio: role = "model"
            case .gemini: role = "gemini"
            case nil: role = "ai"
            }
            transcript = try FullTextImport.transcript(text, assistantRole: role)
            url = sourceURL
            if let html, !transcript.isGoogleSearch { clipboardHTML = (html, base ?? sourceURL) }
        }
        try Task.checkCancellation()
        let body = try transcript.blocks()
        let blocks = clipboardHTML.map {
            FullTextFormatting.blocks(from: $0.0, base: $0.1, transcript: transcript, plain: body)
        } ?? body
        guard !blocks.isEmpty else { throw WriterError.validation("取り込める本文がありません。") }
        var summary = transcript.turns.first?.heading == nil ? "テキスト" : "対話　\(transcript.turns.count)発言"
        if case .fullText(let text, _, _, _) = source, text.prefix(240).contains("AI モード"),
           text.prefix(240).contains("メイン コンテンツにスキップ") {
            summary += "　書式の一部を判別できませんでした。本文と発言の区切りをご確認ください。"
        }
        return try textOnly(blocks, transcript: transcript, url: url, summary: summary)
    }

    // Convert once, before preview. The editor and Notion receive the same plain
    // paragraphs. A conversation's own URL belongs in the separate URL property.
    static func textOnly(_ input: [[String: Any]], transcript: Transcript, url: URL?, summary: String) throws -> Prepared {
        var blocks: [[String: Any]] = []
        var pendingSpeaker: String?
        func append(_ text: String) {
            blocks.append(WebClip.block("paragraph", runs: WebClip.textRuns(text, link: nil)))
        }
        for block in input {
            try Task.checkCancellation()
            let raw: String
            if let table = block["table"] as? [String: Any], let rows = table["children"] as? [[String: Any]] {
                raw = rows.compactMap { row -> String? in
                    guard let data = row["table_row"] as? [String: Any],
                          let cells = data["cells"] as? [[[String: Any]]] else { return nil }
                    return cells.map { runs in
                        runs.compactMap { ($0["text"] as? [String: Any])?["content"] as? String }.joined()
                    }.joined(separator: "　")
                }.joined(separator: "\n")
            } else {
                raw = FullTextFormatting.text(in: block)
            }
            if block["type"] as? String == "speaker" {
                pendingSpeaker = raw
                continue
            }
            let text = removingURLs(raw)
            guard text.webText != nil else { continue }
            if let speaker = pendingSpeaker { append(speaker); pendingSpeaker = nil }
            append(text)
        }
        guard !blocks.isEmpty else { throw WriterError.validation("取り込める本文がありません。") }
        let title = transcript.suggestedTitle(from: blocks)
        return Prepared(blocks: blocks, title: removingURLs(title).webText ?? "取り込んだ対話", url: url, summary: summary)
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static func removingURLs(_ text: String) -> String {
        guard text.localizedCaseInsensitiveContains("http"), let detector else { return text }
        let value = NSMutableString(string: text)
        for match in detector.matches(in: text, range: NSRange(location: 0, length: value.length)).reversed() {
            let url = value.substring(with: match.range).lowercased()
            if url.hasPrefix("https://") || url.hasPrefix("http://") {
                value.deleteCharacters(in: match.range)
            }
        }
        return value as String
    }
}
