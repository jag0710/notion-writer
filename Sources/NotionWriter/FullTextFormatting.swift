import Foundation
import NotionWriterCore

enum FullTextFormatting {
    /// Read only the message subtrees from a whole-page ChatGPT paste. HTML
    /// from the clipboard is parsed locally, never executed or fetched.
    static func chatGPT(text: String, html: String) throws -> Transcript? {
        guard html.contains("data-message-author-role"), let document = WebDocument(html: html, base: nil),
              let nodes = try? document.root.nodes(forXPath: "descendant-or-self::*[@data-message-author-role='user' or @data-message-author-role='assistant']"),
              nodes.count >= 2 else { return nil }
        func compact(_ value: String) -> String {
            value.filter { !$0.isWhitespace && $0 != "\u{200B}" && $0 != "\u{FFFC}" }
        }
        // The plain clipboard may be longer than the HTML. Never silently
        // drop a tail or import text absent from the user's visible selection.
        if let last = text.split(whereSeparator: \.isNewline).last(where: { !$0.allSatisfy(\.isWhitespace) }),
           !compact(document.root.stringValue ?? "").contains(compact(String(last))) { return nil }
        var remaining = compact(text)[...]
        var turns: [Transcript.Turn] = []
        for case let node as XMLElement in nodes {
            try Task.checkCancellation()
            guard let role = node.value("data-message-author-role") else { return nil }
            let body = messageText(node).trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: #"\n[ \t\n]*\n"#, with: "\n\n", options: .regularExpression)
            guard !body.isEmpty else { continue }
            for line in body.split(whereSeparator: \.isNewline) {
                let content = compact(String(line))
                if content.isEmpty { continue }
                guard let range = remaining.range(of: content) else { return nil }
                remaining = remaining[range.upperBound...]
            }
            // Validate with the original words before dropping inline anchors.
            removeLinks(in: node)
            let cleaned = messageText(node).trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: #"\n[ \t\n]*\n"#, with: "\n\n", options: .regularExpression)
            turns.append(.init(speaker: role, markdown: cleaned))
        }
        guard turns.first?.speaker == "user", turns.contains(where: { $0.speaker == "assistant" }) else { return nil }
        return Transcript(turns: turns)
    }

    static func removeLinks(in root: XMLElement) {
        let links = try? root.nodes(forXPath: ".//a[@href] | .//*[@role='link']")
        for link in (links ?? []).reversed() { link.detach() }
    }

    private static func messageText(_ node: XMLNode, depth: Int = 0) -> String {
        guard depth < 128 else { return "" }
        guard let element = node as? XMLElement else { return node.kind == .text ? node.stringValue ?? "" : "" }
        let tag = element.name ?? ""
        let testID = element.value("data-testid") ?? ""
        guard !["button", "img", "svg", "style", "script", "video", "iframe", "input", "aside", "nav", "canvas"].contains(tag),
              element.attribute(forName: "hidden") == nil, element.value("aria-hidden") != "true",
              !["button", "img", "toolbar"].contains(element.value("role") ?? ""),
              !testID.contains("citation"), testID != "sources", testID != "web-search-source",
              element.value("class")?.split(separator: " ").contains("sr-only") != true else { return "" }
        if tag == "br" { return "\n" }
        let children = (element.children ?? []).map { messageText($0, depth: depth + 1) }
        if tag == "tr" {
            let cells = children.compactMap { $0.webText }
            return "\n" + cells.joined(separator: "　") + "\n"
        }
        let body = children.joined()
        if tag == "pre" { return "\n~~~\n" + body + "\n~~~\n" }
        return ["div", "p", "li", "h1", "h2", "h3", "h4", "h5", "h6", "section", "blockquote"].contains(tag)
            ? "\n" + body + "\n" : body
    }

    static func blocks(from html: String, base: URL?, transcript: Transcript, plain: [[String: Any]]) -> [[String: Any]] {
        guard let document = WebDocument(html: html, base: base),
              let body = document.root.firstElement(where: { $0.name == "body" }) else { return plain }
        func readBlocks() -> [[String: Any]] {
            WebClip.parts(in: body, base: base).compactMap { part -> [String: Any]? in
                guard case .block(let block) = part else { return nil }
                return block
            }
        }
        let aligned = speakerHeadings(in: readBlocks(), transcript: transcript)
        let plainText = visibleText(plain)
        if !plainText.isEmpty, visibleText(aligned) == plainText, keepsStructure(of: plain, in: aligned) {
            removeLinks(in: body)
            return speakerHeadings(in: readBlocks(), transcript: transcript)
        }
        // Partial HTML must never replace the plain paste. Only remove labels
        // which have a unique, unambiguous position in the visible text.
        let labels = (try? body.nodes(forXPath: ".//a[@href] | .//*[@role='link']")) ?? []
        guard !labels.isEmpty, labels.count <= 256 else { return plain }
        let values = plain.map { unlinkedText(in: $0) }
        let full = values.joined(separator: "\n")
        let unique = Set(labels.compactMap { $0.stringValue?.webText }).filter { label in
            guard let range = full.range(of: label), full[range.upperBound...].range(of: label) == nil else { return false }
            return aligned.contains { text(in: $0) == label }
        }
        guard !unique.isEmpty else { return plain }
        return zip(plain, values).map { block, value in
            guard block["type"] as? String != "speaker", unique.contains(value) else { return block }
            return WebClip.block("paragraph", runs: [])
        }
    }

    private static func runs(in block: [String: Any]) -> [[String: Any]] {
        guard let kind = block["type"] as? String, let content = block[kind] as? [String: Any] else { return [] }
        return content["rich_text"] as? [[String: Any]] ?? []
    }

    static func unlinkedText(in block: [String: Any]) -> String {
        unlinkedText(runs(in: block))
    }

    static func unlinkedText(_ runs: [[String: Any]]) -> String {
        runs.compactMap { run -> String? in
            guard let text = run["text"] as? [String: Any], text["link"] == nil else { return nil }
            return text["content"] as? String
        }.joined()
    }

    static func text(in block: [String: Any]) -> String {
        runs(in: block).compactMap { ($0["text"] as? [String: Any])?["content"] as? String }.joined()
    }

    private static func visibleText(_ blocks: [[String: Any]]) -> String {
        blocks.flatMap { block in
            text(in: block).split(whereSeparator: \.isWhitespace)
        }.joined(separator: " ")
    }

    private static func keepsStructure(of plain: [[String: Any]], in rich: [[String: Any]]) -> Bool {
        func structuralBlocks(_ blocks: [[String: Any]]) -> [String] {
            blocks.compactMap { block in
                guard let kind = block["type"] as? String,
                      kind != "paragraph" || text(in: block).webText == nil else { return nil }
                return kind + "\n" + text(in: block)
            }
        }
        let existing = structuralBlocks(plain)
        var index = 0
        for block in structuralBlocks(rich) where index < existing.count && existing[index] == block {
            index += 1
        }
        return index == existing.count
    }

    private static func speakerHeadings(in blocks: [[String: Any]], transcript: Transcript) -> [[String: Any]] {
        let turns = transcript.turns.filter { $0.heading != nil }
        guard !turns.isEmpty else { return blocks }
        var index = 0
        return blocks.map { block in
            guard turns.indices.contains(index), let kind = block["type"] as? String,
                  kind == "paragraph" || kind.hasPrefix("heading_"),
                  let label = text(in: block).webText else { return block }
            let turn = turns[index]
            let name = label.trimmingCharacters(in: CharacterSet(charactersIn: ":："))
            let role = FullTextImport.role(for: name, defaultAssistant: turn.speaker)
            guard role == turn.speaker, let heading = turn.heading else { return block }
            index += 1
            return Transcript.speaker(heading)
        }
    }
}
