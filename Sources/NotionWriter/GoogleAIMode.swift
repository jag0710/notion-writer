import Foundation
import NotionWriterCore

/// Safari's plain text includes thumbnail alt text and the entire search sidebar.
/// Read only matched question/answer pairs from the same paste. Never load the page.
enum GoogleAIMode {
    static func prepare(text: String, html: String, url: URL?) throws -> ConversationImport.Prepared? {
        guard html.contains("data-dvz-sf"), html.contains("main-col"),
              let document = WebDocument(html: html, base: nil),
              let turns = try? document.root.nodes(forXPath: "descendant-or-self::*[@data-dvz-sf='aim']"),
              !turns.isEmpty else { return nil }

        // A truncated rich representation must not discard the end of the paste.
        let footer = ["前のプロンプトにスキップする", "AI モードの回答が作成されました", "質問する"]
        if let last = text.split(whereSeparator: \.isNewline).reversed().compactMap({ String($0).webText })
            .first(where: { !footer.contains($0) }),
           !compact(document.root.stringValue ?? "").contains(compact(last)) { return nil }

        var blocks: [[String: Any]] = []
        var questions: [String] = []
        var remaining = compact(text)[...]
        // Do not silently substitute unrelated HTML for the visible paste, or import
        // only the turns which happened to parse when one of them is incomplete.
        for turn in turns {
            try Task.checkCancellation()
            guard let prompts = try? turn.nodes(forXPath: ".//div[@data-rfsp]"),
                  prompts.count == 1, let question = prompts.first?.stringValue?.webText,
                  let columns = try? turn.nodes(forXPath: ".//*[@data-container-id='main-col']"),
                  columns.count == 1, let column = columns.first as? XMLElement,
                  let match = remaining.range(of: compact(question)) else { return nil }
            remaining = remaining[match.upperBound...]
            let sources = references(in: turn)
            sanitize(column)
            let answer = WebClip.parts(in: column, base: nil).compactMap { part -> [String: Any]? in
                guard case .block(let block) = part, FullTextFormatting.text(in: block).webText != nil else { return nil }
                return block
            }
            guard !answer.isEmpty else { return nil }
            for block in answer {
                let value = compact(FullTextFormatting.text(in: block))
                guard !value.isEmpty, let range = remaining.range(of: value) else { return nil }
                remaining = remaining[range.upperBound...]
            }
            questions.append(question)
            blocks += try MarkdownBody.blocks("## あなた")
            blocks.append(WebClip.block("paragraph", runs: WebClip.textRuns(question, link: nil)))
            blocks += try MarkdownBody.blocks("## Google AI モード")
            blocks += answer
            if !sources.isEmpty {
                blocks += try MarkdownBody.blocks("### 出典")
                for (label, link) in sources {
                    blocks.append(WebClip.block("bulleted_list_item", runs: WebClip.textRuns(label, link: link)))
                }
            }
        }
        let displayed = questions.count <= 3 ? questions : [questions[0], "…", questions[questions.count - 1]]
        let summary = displayed.map { $0.count > 24 ? String($0.prefix(24)) + "…" : $0 }.joined(separator: "  /  ")
        return .init(blocks: blocks, title: Transcript(turns: [], title: questions[0]).suggestedTitle(from: blocks),
                     url: url, aiStudioBookmark: nil,
                     summary: "Google 検索・AI モード　\(questions.count)往復\n" + String(summary.prefix(110)))
    }

    private static func compact(_ value: String) -> String {
        value.filter { !$0.isWhitespace && $0 != "\u{200B}" && $0 != "\u{FFFC}" }
    }

    private static func sanitize(_ element: XMLElement) {
        if element.value("role") == "heading" { element.name = "h3" }
        if element.name == "span", element.value("role") == "link", element.value("tabindex") == "0" {
            element.name = "li"
        }
        for case let child as XMLElement in element.children ?? [] {
            let tag = child.name ?? ""
            let countButton = child.value("role") == "button" &&
                child.stringValue?.webText?.range(of: #"^\+\d+$"#, options: .regularExpression) != nil
            if ["button", "img", "svg", "iframe", "video", "input"].contains(tag) ||
                child.value("data-ignore-copy") != nil || child.value("aria-hidden") == "true" || countButton {
                child.detach()
            } else {
                sanitize(child)
            }
        }
    }

    private static func references(in turn: XMLNode) -> [(String, URL)] {
        let paths = [".//*[@data-container-id='main-col']//a[@aria-label and @href]",
                     ".//*[@data-container-id='rhs-col']//a[@href]"]
        var result: [(String, URL)] = []
        var seen = Set<String>()
        for path in paths {
            for case let anchor as XMLElement in (try? turn.nodes(forXPath: path)) ?? [] {
                guard let label = anchor.value("aria-label")?.webText ?? anchor.stringValue?.webText,
                      let url = WebResource.url(anchor.value("href")),
                      seen.insert(url.absoluteString).inserted else { continue }
                result.append((label, url))
            }
        }
        return result
    }

    /// A plain paste has no reliable image or link boundaries. Prefer leaving
    /// ambiguous text visible to dropping parts of an answer.
    static func plainTranscript(_ lines: [String]) -> Transcript? {
        let header = lines.prefix(20).map { $0.trimmingCharacters(in: .whitespaces) }
        guard header.first?.hasPrefix("メイン コンテンツにスキップ") == true,
              header.contains("AI モード"), header.contains("すべて"),
              let menu = header.firstIndex(of: "もっと見る"),
              lines.contains("パーソナライズなしで試す") || lines.contains("前のプロンプトにスキップする"),
              !lines.contains(where: { $0.hasPrefix("~~~") || $0.hasPrefix("\u{60}\u{60}\u{60}") }) else { return nil }
        let content = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        var index = menu + 1
        if content.indices.contains(index), ["PRO", "ULTRA"].contains(content[index]) { index += 1 }
        var turns: [Transcript.Turn] = []
        var question: String?
        var body: [String] = []
        var gap = 0
        func finish(_ cards: [[String]] = []) {
            guard let prompt = question else { return }
            turns.append(.init(speaker: "user", markdown: prompt))
            if !body.isEmpty {
                turns.append(.init(speaker: "ai", markdown: body.joined(separator: "\n"), sourceCards: cards))
            }
            question = nil
            body = []
        }
        while index < content.count {
            let line = content[index]
            index += 1
            if line.isEmpty { gap += 1; continue }
            defer { gap = 0 }
            if ["パーソナライズなしで試す", "前のプロンプトにスキップする",
                "AI モードの回答が作成されました"].contains(line) {
                finish()
                continue
            }
            if question == nil { question = line; continue }
            if line.range(of: #"^\+\d+$"#, options: .regularExpression) != nil, gap > 0, !body.isEmpty {
                if gap >= 3, let group = sourceGroup(in: content, from: index) {
                    finish(group.cards)
                    index = group.end
                } else if gap >= 3 {
                    body.append(line)
                }
                continue
            }
            if gap > 0, !body.isEmpty { body.append("") }
            body.append(line)
        }
        finish()
        guard turns.contains(where: { $0.speaker == "ai" }) else { return nil }
        return Transcript(turns: turns)
    }

    private static func sourceGroup(in lines: [String], from start: Int) -> (cards: [[String]], end: Int)? {
        var index = start
        var cards: [[String]] = []
        while index < lines.count {
            while index < lines.count, lines[index].isEmpty { index += 1 }
            guard index + 2 < lines.count, lines[index].count <= 60, !lines[index + 1].isEmpty,
                  lines[index + 2].hasSuffix("...") || lines[index + 2].hasSuffix("…") else { break }
            cards.append(Array(lines[index...index + 1]))
            index += 3
        }
        return cards.isEmpty ? nil : (cards, index)
    }
}
