import Foundation
import NotionWriterCore

enum FullTextFormatting {
    static func blocks(from html: String, base: URL?, transcript: Transcript, plain: [[String: Any]]) -> [[String: Any]] {
        guard let document = WebDocument(html: html, base: base),
              let body = document.root.firstElement(where: { $0.name == "body" }) else { return plain }
        let rich = WebClip.parts(in: body, base: base).compactMap { part -> [String: Any]? in
            switch part {
            case .block(let block):
                return block
            case .image:
                return nil
            }
        }
        let aligned = speakerHeadings(in: rich, transcript: transcript)
        let plainText = visibleText(plain)
        if !plainText.isEmpty, visibleText(aligned) == plainText, keepsStructure(of: plain, in: aligned) {
            return aligned
        }
        // Browser controls or a service-specific cleanup can make the visible streams differ.
        // Keep the text parser's order and formatting, and restore links with a unique label.
        return restoreLinks(to: plain, from: rich)
    }

    private static func runs(in block: [String: Any]) -> [[String: Any]] {
        guard let kind = block["type"] as? String, let content = block[kind] as? [String: Any] else { return [] }
        return content["rich_text"] as? [[String: Any]] ?? []
    }

    private static func text(in block: [String: Any]) -> String {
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
            return (try? MarkdownBody.blocks("## " + heading))?.first ?? block
        }
    }

    private static func restoreLinks(to plain: [[String: Any]], from rich: [[String: Any]]) -> [[String: Any]] {
        var destinations: [String: Set<String>] = [:]
        for block in rich {
            for run in runs(in: block) {
                guard let value = run["text"] as? [String: Any], let label = value["content"] as? String,
                      label.count > 1, label.webText == label,
                      let link = (value["link"] as? [String: String])?["url"] else { continue }
                destinations[label, default: []].insert(link)
            }
        }
        guard !destinations.isEmpty else { return plain }
        let fullText = plain.map { text(in: $0) }.joined(separator: "\n")
        let labels = destinations.keys.sorted { $0.count == $1.count ? $0 < $1 : $0.count > $1.count }
        // Limit label matching on large full-page copies.
        guard labels.count <= 256 else { return plain }
        let links = labels.compactMap { label -> (String, String)? in
            guard let values = destinations[label], values.count == 1, let url = values.first,
                  let first = fullText.range(of: label, options: .literal),
                  fullText.range(of: label, options: .literal, range: first.upperBound..<fullText.endIndex) == nil else { return nil }
            return (label, url)
        }
        guard !links.isEmpty else { return plain }
        return plain.map { block in
            guard let kind = block["type"] as? String, kind != "code",
                  var content = block[kind] as? [String: Any], !runs(in: block).isEmpty else { return block }
            content["rich_text"] = runs(in: block).flatMap { run -> [[String: Any]] in
                guard let value = run["text"] as? [String: Any],
                      value["link"] == nil, (run["annotations"] as? [String: Bool])?["code"] != true else { return [run] }
                var fragments = [run]
                for (label, url) in links {
                    fragments = fragments.flatMap { fragment -> [[String: Any]] in
                        guard let data = fragment["text"] as? [String: Any], data["link"] == nil,
                              let string = data["content"] as? String,
                              let match = string.range(of: label, options: .literal) else { return [fragment] }
                        func piece(_ value: Substring, link: String? = nil) -> [String: Any]? {
                            guard !value.isEmpty else { return nil }
                            var piece = data
                            piece["content"] = String(value)
                            piece["link"] = link.map { ["url": $0] }
                            var next = fragment
                            next["text"] = piece
                            return next
                        }
                        return [piece(string[..<match.lowerBound]), piece(string[match], link: url),
                                piece(string[match.upperBound...])].compactMap { $0 }
                    }
                }
                return fragments
            }
            var result = block
            result[kind] = content
            return result
        }
    }
}
