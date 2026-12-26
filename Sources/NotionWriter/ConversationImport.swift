import Foundation
import NotionWriterCore

enum ConversationImport {
    enum Source: Sendable {
        case url(URL)
        case safari(SafariConversation)
        case fullText(String, sourceURL: URL? = nil, html: String? = nil, base: URL? = nil)
        case prepared(Prepared)
        case aiStudio(url: URL?, file: URL, remember: Bool)
    }

    struct Prepared: @unchecked Sendable {
        let blocks: [[String: Any]]
        let title: String
        let url: URL?
        let aiStudioBookmark: AIStudioAccess.Bookmark?
        var summary: String = ""
    }

    static func prepare(_ source: Source, loadChat: @Sendable (ConversationLink) async throws -> Transcript = { try await ChatShare.load($0) }) async throws -> Prepared {
        let transcript: Transcript
        let url: URL?
        var bookmark: AIStudioAccess.Bookmark?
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
        case .aiStudio(let original, let file, let remember):
            if let original {
                guard case .aiStudio(let id) = try ConversationLink(original) else {
                    throw WriterError.validation("Google AI Studioの対話URLを確認してください。")
                }
                if remember, id != "new_chat", let data = AIStudioAccess.makeBookmark(for: file) {
                    bookmark = AIStudioAccess.Bookmark(id: id, data: data)
                }
            }
            transcript = try AIStudioAccess.read(file: file)
            url = original
        }
        try Task.checkCancellation()
        let body = try transcript.blocks()
        let plainBlocks = transcript.isGoogleSearch ? body.map(GoogleAIMode.unlink) : body
        let blocks = clipboardHTML.map {
            FullTextFormatting.blocks(from: $0.0, base: $0.1, transcript: transcript, plain: plainBlocks)
        } ?? plainBlocks
        guard !blocks.isEmpty else { throw WriterError.validation("取り込める本文がありません。") }
        var summary = transcript.turns.first?.heading == nil ? "テキスト" : "対話　\(transcript.turns.count)発言"
        if case .fullText(let text, _, _, _) = source, text.prefix(240).contains("AI モード"),
           text.prefix(240).contains("メイン コンテンツにスキップ") {
            summary += "　書式の一部を判別できませんでした。本文と発言の区切りをご確認ください。"
        }
        return Prepared(blocks: blocks, title: transcript.suggestedTitle(from: blocks), url: url,
                        aiStudioBookmark: bookmark, summary: summary)
    }
}

enum AIStudioAccess {
    static let storeName = "ai-studio-files"

    struct Bookmark: Sendable {
        let id: String
        let data: Data
    }

    static func makeBookmark(for file: URL) -> Data? {
        (try? file.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess]))
            ?? (try? file.bookmarkData(options: .minimalBookmark))
    }

    static func resolve(_ data: Data) -> URL? {
        var stale = false
        let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
        let file = (try? URL(resolvingBookmarkData: data, options: options.union(.withSecurityScope),
                             relativeTo: nil, bookmarkDataIsStale: &stale))
            ?? (try? URL(resolvingBookmarkData: data, options: options,
                         relativeTo: nil, bookmarkDataIsStale: &stale))
        return stale ? nil : file
    }

    static func read(file: URL) throws -> Transcript {
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        let invalid = WriterError.validation("Google AI Studioの対話データを読み取れませんでした。Google Driveに保存された対話ファイルを選び直すか、「対話を取り込む」の貼り付け欄を使ってください。")
        guard file.isFileURL, (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let handle = try? FileHandle(forReadingFrom: file) else { throw invalid }
        defer { try? handle.close() }
        let limit = 10 * 1024 * 1024
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let prompt = root["chunkedPrompt"] as? [String: Any],
              let chunks = prompt["chunks"] as? [[String: Any]] else { throw invalid }

        let turns = chunks.compactMap { chunk -> Transcript.Turn? in
            guard let role = chunk["role"] as? String, role == "user" || role == "model",
                  chunk["isThought"] as? Bool != true else { return nil }
            let parts = chunk["parts"] as? [[String: Any]] ?? []
            let plain = chunk["text"] as? String
            let text: String
            if let plain, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                text = plain
            } else {
                text = parts.filter { $0["isThought"] as? Bool != true && $0["thought"] as? Bool != true }
                    .compactMap { $0["text"] as? String }.joined(separator: "\n\n")
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return Transcript.Turn(speaker: role, markdown: text)
        }
        guard !turns.isEmpty else { throw invalid }
        return Transcript(turns: turns, title: root["title"] as? String)
    }
}
