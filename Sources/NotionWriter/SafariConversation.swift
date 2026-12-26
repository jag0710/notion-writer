import AppKit
import NotionWriterCore

/// Only reads the currently displayed conversation, after an explicit button press.
struct SafariConversation {
    let url: URL
    let transcript: Transcript
    let skipped: Int

    var text: String {
        transcript.turns.map { turn in
            guard let heading = turn.heading else { return turn.markdown }
            return heading + "：\n" + turn.markdown
        }.joined(separator: "\n\n")
    }

    var summary: String {
        let turns = transcript.turns
        let count = turns.first?.heading == nil ? "話者を識別できなかったため、表示テキストを取得" : "\(turns.count)発言を取得"
        let warning = skipped == 0 ? "" : "（判別できない\(skipped)件を除外）"
        let end = String((turns.last?.markdown ?? "").suffix(42)).replacingOccurrences(of: "\n", with: " ")
        return "\(url.host ?? "Safari")  ·  \(count)\(warning)\n末尾「\(end)」\n未読み込みの発言は含まれません。先頭と末尾を確認してください。"
    }

    private struct Snapshot: Decodable {
        struct Entry: Decodable { let index: Int; let user: Bool; let text: String }
        let url: URL
        let entries: [Entry]
        let count: Int
        let skipped: Int
        let fallback: String?
    }

    static let unsupported = WriterError.validation("Safariの手前のウインドウでGemini、Google AI Studio、ChatGPTの対話を開いてください。")
    static let permissions = "Safariの設定 → 詳細 →「Webデベロッパ用の機能を表示」をオンにし、デベロッパの「Apple EventからのJavaScriptを許可」を確認してください。Macのシステム設定 → プライバシーとセキュリティ → オートメーションでもSafariの操作を許可します。"

    static func parse(_ json: String, expectedURL: URL? = nil, additional: [String] = []) throws -> Self {
        guard json.utf8.count <= 10 * 1024 * 1024, json != "too-large" else {
            throw WriterError.validation("対話が大きすぎます。分けて貼り付けてください。")
        }
        guard let data = try? JSONDecoder().decode(Snapshot.self, from: Data(json.utf8)),
              let link = try? ConversationLink(data.url) else { throw unsupported }
        if let expectedURL, (try? ConversationLink(expectedURL)) != link {
            throw WriterError.validation("入力したURLとSafariで表示中の対話が異なります。目的の対話を開いてください。")
        }
        // The same DOM slots can be populated at different scroll positions.
        // Never deduplicate by text: two questions can intentionally be identical.
        var entries = data.entries
        var skipped = data.skipped
        if case .aiStudio = link {
            var byIndex: [Int: Snapshot.Entry] = [:]
            for frame in [data] + (try additional.map { try JSONDecoder().decode(Snapshot.self, from: Data($0.utf8)) }) {
                guard frame.url == data.url, frame.count == data.count else {
                    throw WriterError.validation("読み取り中に対話が変わりました。表示が落ち着いてから再取得してください。")
                }
                for entry in frame.entries {
                    if let old = byIndex[entry.index] {
                        guard old.user == entry.user else {
                            throw WriterError.validation("発言の順序が変わりました。もう一度取得してください。")
                        }
                        if old.text.utf8.count >= entry.text.utf8.count { continue }
                    }
                    byIndex[entry.index] = entry
                }
            }
            entries = byIndex.values.sorted { $0.index < $1.index }
            let users = entries.filter(\.user).count
            skipped = max(abs(users - (entries.count - users)), data.count / 3 - users)
        }
        let role: String
        switch link {
        case .gemini: role = "gemini"
        case .aiStudio: role = "model"
        case .chatGPTPrivate, .chatGPTShared: role = "assistant"
        }
        var turns = entries.compactMap { entry -> Transcript.Turn? in
            guard !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .init(speaker: entry.user ? "user" : role, markdown: entry.text)
        }
        if turns.isEmpty, let fallback = data.fallback?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
            turns = [.init(speaker: "text", markdown: fallback)]
        }
        guard !turns.isEmpty else {
            throw WriterError.validation("対話の本文を取得できませんでした。読み込みを待つか、コピーした文章を貼り付けてください。")
        }
        return Self(url: expectedURL ?? data.url, transcript: Transcript(turns: turns), skipped: skipped)
    }

    @MainActor static func capture(expectedURL: URL?) throws -> Self {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").isEmpty == false,
              let script = NSAppleScript(source: appleScript) else { throw unsupported }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error {
            if (error[NSAppleScript.errorNumber] as? Int) == -1743 {
                throw WriterError.validation("Safariの操作が許可されていません。" + permissions)
            }
            throw WriterError.validation("Safariから読み取れませんでした。" + permissions)
        }
        guard result.numberOfItems > 0, let first = result.atIndex(1)?.stringValue else { throw unsupported }
        let rest = (1..<result.numberOfItems).compactMap { result.atIndex($0 + 1)?.stringValue }
        return try parse(first, expectedURL: expectedURL, additional: rest)
    }

    // The script is constant. Never interpolate a user's URL or page content into it.
    static var appleScript: String {
        let source = javascript.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return """
        tell application id "com.apple.Safari"
            if (count of windows) is 0 then return ""
            set selectedPage to current tab of front window
            set pageAddress to URL of selectedPage
            if not (pageAddress starts with "https://gemini.google.com/" or pageAddress starts with "https://aistudio.google.com/" or pageAddress starts with "https://chatgpt.com/" or pageAddress starts with "https://chat.openai.com/") then return ""
            set reader to "\(source)"
            set frames to {(do JavaScript reader in selectedPage)}
            if pageAddress starts with "https://aistudio.google.com/" then
                set steps to do JavaScript "\(loadStudio)" in selectedPage
                repeat with i from 1 to steps
                    delay 0.35
                    if (URL of current tab of front window) is not pageAddress then return ""
                    set end of frames to (do JavaScript reader in selectedPage)
                end repeat
            end if
            return frames
        end tell
        """
    }

    // Studio replaces offscreen turns with placeholders. Sample both ends and
    // intermediate screens, then restore the original position. Never click a turn.
    static let loadStudio = """
    (() => {
      if (location.origin !== 'https://aistudio.google.com') return 0;
      const turns = Array.from(document.querySelectorAll('ms-chat-turn'));
      if (!turns.length) return 0;
      for (let el = turns[0].parentElement; el; el = el.parentElement) {
        if (el.scrollHeight <= el.clientHeight || !['auto','scroll'].includes(getComputedStyle(el).overflowY)) continue;
        const y = el.scrollTop, address = location.href;
        const steps = Math.min(12, Math.max(2, Math.ceil(el.scrollHeight / Math.max(1,el.clientHeight))));
        let position = 0;
        const advance = () => {
          if (location.href !== address || !el.isConnected) return;
          const top = position < steps ? (el.scrollHeight-el.clientHeight)*position/(steps-1) : y;
          el.scrollTo({top,behavior:'instant'});
          if (++position <= steps) setTimeout(advance, 370);
        };
        advance();
        return steps + 1;
      }
      return 0;
    })()
    """

    static let javascript = #"""
    (() => {
      const site = location.hostname;
      if (location.protocol !== 'https:' || location.port ||
          !['gemini.google.com','aistudio.google.com','chatgpt.com','chat.openai.com'].includes(site)) return '';
      const gemini = site === 'gemini.google.com', studio = site === 'aistudio.google.com';
      const selector = gemini ? 'user-query,model-response' :
        studio ? 'ms-chat-turn,ms-prompt-turn,[data-turn-role]' :
        '[data-message-author-role="user"],[data-message-author-role="assistant"]';
      const omit = 'a[href],[role="link"],script,style,button,nav,aside,iframe,canvas,img,picture,video,audio,[role="img"],[data-testid*="citation"],[data-testid="sources"],[data-testid="web-search-source"],.citation,.source-pill,textarea,form,input,svg,[hidden],[aria-hidden="true"],[role="button"],[contenteditable="true"],model-thoughts,ms-thought-chunk,ms-thoughts,ms-thoughts-container,ms-thought-block,ms-thinking-chunk,[role="toolbar"],thinking-panel,.thinking-panel,.thoughts,.thought-chunk,[data-is-thought="true"],.cdk-visually-hidden,.sr-only';
      function shown(el) {
        if (el.closest(omit)) return false;
        for (let p = el; p; p = p.parentElement) {
          const css = getComputedStyle(p);
          if (css.display === 'none' || css.visibility === 'hidden') return false;
        }
        return true;
      }
      function read(node) {
        if (node.nodeType === 3) return node.textContent;
        if (node.nodeType !== 1 || node.matches(omit)) return '';
        const css = getComputedStyle(node);
        if (css.display === 'none' || css.visibility === 'hidden') return '';
        if (node.tagName === 'BR') return '\n';
        if (node.tagName === 'TR') {
          const row = Array.from(node.cells, cell => read(cell).trim().replace(/\s+/g,' '));
          return '\n' + row.join('　') + '\n';
        }
        const body = Array.from(node.childNodes,read).join('');
        if (!body.trim()) return body;
        if (node.tagName === 'PRE') return '\n~~~\n' + body + '\n~~~\n';
        // Keep a metric and its label together, only within the same small card.
        if (!studio && !gemini && node.children.length >= 2 && node.children.length <= 3) {
          const fields = body.trim().split(/\s*\n\s*/);
          if (fields.length >= 2 && fields.length <= 3 && fields[0].length <= 42 &&
              /^(?:v?\d[\d.,]*)(?:\s*[%％]|件|人|万|[kKmM])?$/.test(fields[1])) {
            fields[1] = fields[1].replace(/\s+([%％])/,'$1');
            return '\n' + fields.join('　') + '\n';
          }
        }
        return /^(block|flex|grid|list-item|table-row)$/.test(css.display) ? '\n'+body+'\n' : body;
      }
      const clean = text => text.replace(/\n[ \t]+\n/g,'\n\n').replace(/\n{3,}/g,'\n\n').trim();
      const entries = [];
      let skipped = 0;
      const slots = Array.from(document.querySelectorAll(selector)).filter(el => !el.parentElement?.closest(selector));
      for (const [index, turn] of slots.entries()) {
        if (!shown(turn)) continue;
        let user, body;
        if (gemini) {
          user = turn.matches('user-query');
          body = turn.querySelector(user ? '.query-text,.user-query-content' : 'message-content,.model-response-text,.markdown');
        } else if (studio) {
          const label = (turn.getAttribute('data-turn-role') || turn.getAttribute('data-role') ||
            turn.querySelector('.turn-role,.role-label,.role,[data-turn-role]')?.innerText ||
            turn.innerText.trim().split('\n')[0]).trim().toLowerCase();
          if (/^(user|you|あなた|ユーザー)$/.test(label) || turn.matches('.user,.user-turn') || turn.querySelector('.user-prompt-container,.user-turn')) user = true;
          else if (/^(model|assistant|gemini|モデル|google ai studio)$/.test(label) || turn.matches('.model,.model-turn') || turn.querySelector('.model-prompt-container,.model-turn')) user = false;
          else {
            if (turn.querySelector('ms-text-chunk') && !turn.querySelector('ms-thought-chunk')) skipped++;
            continue;
          }
          body = turn.querySelector('.user-prompt-container,.model-prompt-container,.turn-content,.chat-turn-content,.prompt-content,ms-prompt-content');
        } else {
          user = turn.dataset.messageAuthorRole === 'user';
          // One assistant turn may have several markdown sections around widgets.
          body = user ? turn.querySelector('.whitespace-pre-wrap') : turn;
        }
        const target = body || turn;
        const chunks = studio ? Array.from(target.querySelectorAll('ms-text-chunk')).filter(shown) : [];
        let text = chunks.length ? chunks.map(el => clean(read(el))).join('\n\n').trim() :
          (shown(target) ? clean(read(target)) : '');
        if (gemini && user) {
          // Gemini wraps the prompt in an expandable control; its text is deliberately
          // separate from the edit/copy buttons and may be hidden from accessibility.
          const query = turn.querySelector('.query-text') || body || turn;
          function readQuery(el) {
            const copy = el.cloneNode(true);
            copy.querySelectorAll('a[href],[role="link"],button,script,style').forEach(child => child.remove());
            copy.querySelectorAll('br').forEach(br => br.replaceWith('\n'));
            return copy.textContent;
          }
          const lines = Array.from(query.querySelectorAll('.query-text-line'));
          text = clean(lines.length ? lines.map(readQuery).join('\n')
            : readQuery(query));
          text = text.replace(/^(あなたのプロンプト|あなたの発言|You said)[:：]?\s*\n+/i,'');
        }
        if (studio && /^(?:model|user|モデル|ユーザー)\s*(?:\d{1,2}:\d{2}(?:\s*[ap]m)?)?$/i.test(text)) continue;
        if (!body) text = text.replace(/^(user|model|you said|gemini said|あなたの発言|ユーザー|モデル)[:：]?\s*\n+/i,'');
        if (text) entries.push({index,user,text}); else skipped++;
      }
      if (studio && entries.filter(t=>t.user).length > entries.filter(t=>!t.user).length) skipped++;
      const main = document.querySelector('main,[role="main"],ms-chat-session,.conversation-container');
      const fallback = (gemini || studio) && !entries.length && main && shown(main) ? clean(read(main)) : null;
      const result = JSON.stringify({url:location.href,count:slots.length,entries,skipped,fallback});
      return result.length > 10485760 ? 'too-large' : result;
    })()
    """#
}
