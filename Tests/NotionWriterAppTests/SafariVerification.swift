import AppKit
import WebKit
import NotionWriterCore

extension AppVerification {
    @MainActor static func verifySafari(root: URL) async throws {
        var details: NSDictionary?
        let script = NSAppleScript(source: SafariConversation.appleScript)
        try require(script?.compileAndReturnError(&details) == true, "Safari AppleScript syntax error")
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 720, height: 500), configuration: config)
        web.loadHTMLString("<html><body><main></main></body></html>", baseURL: nil)
        for _ in 0..<500 where web.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        func read(_ url: String, html: String) async throws -> String {
            let js = """
            document.querySelector('main').innerHTML = fixture;
            const location = new URL(address);
            return \(SafariConversation.javascript);
            """
            let result = try await web.callAsyncJavaScript(js, arguments: ["address": url, "fixture": html],
                                                           in: nil, contentWorld: .page)
            return result as? String ?? ""
        }

        let gemini = "https://gemini.google.com/u/1/app/abcd0123"
        let studio = "https://aistudio.google.com/prompts/abcdef123456"
        let fixture = """
        <user-query><div class="query-text" role="button"><p class="query-text-line">最初の質問</p></div></user-query>
        <model-response><message-content><model-thoughts>除外</model-thoughts>
        <p>最初の答え</p><a href="https://example.org/">リンク</a><button>除外</button></message-content></model-response>
        <user-query>次の質問</user-query><model-response>最後の答え</model-response>
        """
        let raw = try await read(gemini, html: fixture)
        let capture = try SafariConversation.parse(raw)
        try require(capture.transcript.turns.map(\.speaker) == ["user", "gemini", "user", "gemini"] &&
                    !capture.text.contains("リンク") && !capture.text.contains("https://example.org/") && capture.summary.contains("最後の答え") &&
                    !capture.text.contains("除外"), "Gemini ordering, links, hidden text or preview")
        let chat = try await read("https://chatgpt.com/c/aaaaaaa1-0000-4000-8000-000000000001", html: """
        <aside>履歴</aside>
        <div data-message-author-role="user"><div class="whitespace-pre-wrap">進捗を教えて</div></div>
        <div data-message-author-role="assistant">
        <div class="markdown"><h1>開発状況</h1><p>概要は<a href="https://example.org">こちら</a>です。<button>GitHub +2</button></p></div>
        <div style="display:grid">
          <div><span>最新リリース</span><h1>v1.0</h1><div>本日公開</div></div>
          <div><span>スター</span><h1>12,300</h1></div>
        </div>
        <div class="markdown"><h2>対応状況</h2>
        <table><tr><th>機能</th><th>状況</th></tr><tr><td>出力</td><td>実装済み</td></tr><tr><td>入力</td><td>開発中</td></tr></table></div>
        <div><div>対応率</div><div><span>75</span><span> %</span></div></div>
        <div class="markdown"><p>結論も残す</p><img alt="サムネイル"><button>コピーする</button></div>
        </div>
        <div data-message-author-role="user">もう一度</div>
        <div data-message-author-role="assistant"><span data-testid="citation">参照先</span>最後の回答</div>
        """)
        let result = try await ConversationImport.prepare(.safari(SafariConversation.parse(chat)))
        let body = result.blocks.map { FullTextFormatting.text(in: $0) }.joined(separator: "\n")
        try require(body == """
        あなた
        進捗を教えて
        ChatGPT
        開発状況
        概要はです。
        最新リリース　v1.0　本日公開
        スター　12,300
        対応状況
        機能　状況
        出力　実装済み
        入力　開発中
        対応率　75%
        結論も残す
        あなた
        もう一度
        ChatGPT
        最後の回答
        """ && result.blocks.allSatisfy { $0["type"] as? String == "paragraph" },
                    "ChatGPT lost text around a card, retained controls, or reordered turns: " + body)
        let invalid = try await read("https://gemini.google.com.invalid/app/abcd0123", html: fixture)
        try require(invalid.isEmpty && (try? SafariConversation.parse(raw, expectedURL: URL(string: studio))) == nil,
                    "Unexpected service or conversation accepted")
        let other = try await read(studio, html: """
        <ms-chat-turn><div class="user-prompt-container"><ms-text-chunk>問い</ms-text-chunk></div></ms-chat-turn>
        <ms-chat-turn><div class="model-prompt-container">Model 5:23</div></ms-chat-turn>
        <ms-chat-turn><div class="model-prompt-container"><ms-thought-chunk><ms-text-chunk>除外</ms-text-chunk></ms-thought-chunk>
        <ms-text-chunk>答え</ms-text-chunk><ms-text-chunk>補足</ms-text-chunk></div></ms-chat-turn>
        """)
        let ai = try SafariConversation.parse(other)
        try require(ai.transcript.turns.map(\.speaker) == ["user", "model"] && ai.text.contains("補足") &&
                    !ai.text.contains("除外"), "Studio role or content extraction")
        let first = try await read(studio, html: """
        <ms-chat-turn class="user">同じ質問</ms-chat-turn><ms-chat-turn class="model">答え1</ms-chat-turn>
        <ms-chat-turn></ms-chat-turn><ms-chat-turn class="model">Model 5:23</ms-chat-turn>
        """)
        let last = try await read(studio, html: """
        <ms-chat-turn></ms-chat-turn><ms-chat-turn class="model">Model 5:23</ms-chat-turn>
        <ms-chat-turn class="user">同じ質問</ms-chat-turn><ms-chat-turn class="model">答え2</ms-chat-turn>
        """)
        let merged = try SafariConversation.parse(first, additional: [last, first])
        try require(merged.transcript.turns.map(\.markdown) == ["同じ質問", "答え1", "同じ質問", "答え2"],
                    "Offscreen turns were dropped, duplicated or reordered")
        let fallback = try await read(gemini, html: "<p>発言を区切れないページ</p><textarea>除外</textarea>")
        try require(try SafariConversation.parse(fallback).text == "発言を区切れないページ", "Plain fallback")
        let state = try Self.state(root: root.appendingPathComponent("safari"))
        state.schema = .demo
        state.schema?.properties.append(.init(id: "url", name: "URL", type: "url"))
        let writer = WriterWindow(state: state)
        let window = writer.window!
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let prompt = FullTextPrompt()
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        clipboard.declareTypes([.string], owner: nil)
        clipboard.setString("こちらを貼り付け", forType: .string)
        var pastes = 0
        prompt.clipboard = { pastes += 1; return clipboard }
        var reads = 0
        prompt.readConversation = { _ in reads += 1; return capture }
        prompt.show(in: window) { source in
            await writer.importConversation(source) ? nil : state.status
        }
        guard let sheet = window.attachedSheet else { throw CheckFailure.failed("Missing Safari sheet") }
        func action(_ title: String, in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == title { return button }
            return view.subviews.compactMap { action(title, in: $0) }.first
        }
        func hasSupportLabel(_ view: NSView) -> Bool {
            if let label = view as? NSTextField, label.stringValue == "正式対応：Gemini・Google AI Studio・ChatGPT" { return true }
            return view.subviews.contains(where: hasSupportLabel)
        }
        try require(hasSupportLabel(sheet.contentView!), "Missing supported AI services")
        try require(reads == 0 && pastes == 0 && sheet.frame.height < 250, "Opening the compact chooser read Safari")
        action("選択中のタブを取得", in: sheet.contentView!)?.performClick(nil)
        try require(reads == 1 && state.draft.isEmpty, "Safari was not explicitly read once or wrote to the draft")
        func confirm(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == "本文に追加" { return button }
            return view.subviews.compactMap(confirm).first
        }
        for _ in 0..<200 where confirm(sheet.contentView!) == nil { try await Task.sleep(for: .milliseconds(10)) }
        confirm(sheet.contentView!)?.performClick(nil)
        for _ in 0..<200 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(10)) }
        try require(state.draft.urls["url"] == gemini && state.draft.body.contains("Gemini") &&
                    state.draft.body.contains("最後の答え") && state.draft.title == "最初の質問", "Preview import")
        let beforePaste = state.draft
        prompt.show(in: window) { _ in "Unexpected commit" }
        guard let chooser = window.attachedSheet else { throw CheckFailure.failed("Missing chooser") }
        action("全文貼り付け   ⌘V", in: chooser.contentView!)?.performClick(nil)
        for _ in 0..<200 where confirm(chooser.contentView!) == nil { try await Task.sleep(for: .milliseconds(10)) }
        try require(pastes == 1 && reads == 1 && confirm(chooser.contentView!) != nil &&
                    state.draft == beforePaste, "Paste action did not preview independently of Safari")
        window.endSheet(chooser, returnCode: .cancel)
        print("PASS: Safari script compilation, offline WebKit ChatGPT/Gemini/AI Studio, origin checks, preview and insertion")
    }
}
