import AppKit
import NotionWriterCore

extension AppVerification {
    @MainActor static func verifyConversationImport(root: URL) async throws {
        let location = root.appendingPathComponent("conversation-import")
        let state = try Self.state(root: location)
        OfflineProtocol.conversationSchema = true
        defer { OfflineProtocol.conversationSchema = false }
        await state.sync()
        let writer = WriterWindow(state: state)
        let window = writer.window!
        let buttons = ["本文を追加", "画像を追加", "記事を取り込む", "動画を取り込む", "対話を取り込む"]
        func containsActionRow(_ view: NSView) -> Bool {
            if let row = view as? NSStackView, row.orientation == .horizontal {
                let labels = row.arrangedSubviews.compactMap { ($0 as? NSButton)?.title }
                if Array(labels.prefix(buttons.count)) == buttons && !labels.contains("全文を取り込む") { return true }
            }
            return view.subviews.contains(where: containsActionRow)
        }
        try require(window.contentView.map(containsActionRow) == true, "Import actions are not on the same toolbar")
        let settings = SettingsWindow(state: state)
        let tabs = settings.window?.contentView?.subviews.compactMap { $0 as? NSTabView }.first
        try require(tabs?.tabViewItems.prefix(2).map(\.label) == ["Notionへの接続", "取り込み全般"],
                    "The import settings are not next to the Notion connection tab")

        state.draft.title = "既存タイトル"
        state.draft.tags = ["notes": ["memo"]]
        state.draft.urls = ["other": "https://example.com/other", "url": "https://example.com/previous"]
        writer.toggleBody()
        try require(writer.bodyEditor.pasteMarkdown("既存メモ\n\n- 元の項目"), "Could not prepare the existing note")
        let beforeCancel = state.draft
        window.orderFrontRegardless()
        writer.addConversation()
        guard let sheet = window.attachedSheet else { throw CheckFailure.failed("Full text did not open a sheet") }
        window.endSheet(sheet, returnCode: .cancel)
        window.orderOut(nil)
        await Task.yield()
        try require(state.draft == beforeCancel, "Cancelling the paste sheet changed the draft")

        let id = "aaaaaaa1-0000-4000-8000-000000000001"
        let shared = URL(string: "https://chatgpt.com/share/" + id + "?source=test")!
        let html = try sharedConversationFixture()
        let imported = await writer.importConversation(.url(shared)) { link in
            guard link == .chatGPTShared(id) else { throw CheckFailure.failed("Parsed wrong link") }
            return try ChatShare.parse(html)
        }
        try require(imported && state.draft.title == "既存タイトル" &&
                    state.draft.tags["notes"] == ["memo", "ai"] &&
                    state.draft.urls == ["other": "https://example.com/other", "url": shared.absoluteString], "Import changed title or the unrelated URL")
        let current = writer.bodyEditor.string
        let suggested = try await ConversationImport.prepare(.url(shared)) { _ in try ChatShare.parse(html) }
        try require(suggested.title == "共有対話のタイトル", "Shared conversation title did not reach the importer")
        func headingsHavePrototypeSpacing(_ editor: NSTextView) -> Bool {
            let range = (editor.string as NSString).range(of: "ChatGPT")
            guard range.location != NSNotFound,
                  let style = editor.textStorage?.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle else { return false }
            return abs(style.paragraphSpacingBefore - 17 * writer.bodyEditor.baseFont.pointSize / 15) < 0.01
        }
        try require(headingsHavePrototypeSpacing(writer.bodyEditor) && state.draft.usesTranscriptLayout,
                    "The imported headings lost the prototype spacing")
        let reopened = try Self.state(root: location)
        let reopenedWriter = WriterWindow(state: reopened)
        reopenedWriter.toggleBody()
        try require(headingsHavePrototypeSpacing(reopenedWriter.bodyEditor), "Reopening the draft lost the transcript layout")
        let order = ["既存メモ", "元の項目", "あなた", "質問の本文", "ChatGPT", "元の見出し", "一番目", "二番目"]
        try require(containsInOrder(current, order), "Preview order or Markdown structure was lost")
        try require(current.contains("画像の説明") && current.contains("投票の質問") && current.contains("選択肢A") &&
                    !current.contains("INTERNAL_ONLY") && !current.contains("\u{E200}") && !current.contains("{\""),
                    "Widget text is missing, or internal content leaked into the editor")

        let beforeFailure = state.draft
        let failing = await writer.importConversation(.url(shared)) { _ in throw URLError(.notConnectedToInternet) }
        try require(!failing && state.draft == beforeFailure && writer.bodyEditor.string == current, "Failed fetch changed the editor")
        let cancelled = await writer.importConversation(.url(shared)) { _ in throw CancellationError() }
        try require(!cancelled && state.draft == beforeFailure && state.status.contains("キャンセル"),
                    "Cancelled fetch did not return the cancelled state or changed the draft")
        let pasted = await writer.importConversation(.fullText("前書き\n\n**User:** 行を残す\n\nAssistant: 別サービスの答え\n- [根拠](https://example.com/source)"))
        let plain = await writer.importConversation(.fullText("普通の記録\n改行を保持する\n\n最後の段落"))
        try require(pasted && plain && state.draft.tags["notes"] == ["memo", "ai"] && state.draft.urls["url"] == shared.absoluteString &&
                    containsInOrder(writer.bodyEditor.string, ["前書き", "あなた", "行を残す", "AI", "別サービスの答え", "普通の記録", "最後の段落"]),
                    "Full text import lost a preface, dialogue or ordinary text")

        OfflineProtocol.pageStatus = 200
        await state.submit()
        let payload = try conversationJSON(OfflineProtocol.pagePayload ?? Data())
        let blocks = payload["children"] as? [[String: Any]] ?? []
        let document = conversationText(blocks)
        let properties = payload["properties"] as? [String: [String: Any]]
        let links = conversationLinks(blocks)
        try require(state.draft.isEmpty && containsInOrder(document, order) &&
                    containsInOrder(document, ["動画の補足", "前書き", "別サービスの答え", "普通の記録\n改行を保持する", "最後の段落"]) &&
                    blocks.contains { $0["type"] as? String == "heading_3" } &&
                    blocks.contains { $0["type"] as? String == "bulleted_list_item" } &&
                    properties?["url"]?["url"] as? String == shared.absoluteString &&
                    properties?["other"]?["url"] as? String == "https://example.com/other" &&
                    (properties?["notes"]?["multi_select"] as? [[String: String]])?.compactMap { $0["id"] } == ["memo", "ai"] &&
                    links.contains("https://example.com/source"),
                    "Notion request lost the bookmark-free URL, paragraph breaks, links, or ordered content")
        let privateURL = URL(string: "https://chatgpt.com/c/" + id)!
        let aiURL = URL(string: "https://aistudio.google.com/prompts/abcdef12345")!
        let privateBrowser = await writer.importConversation(.fullText("You said: 質問\nChatGPT said: 回答", sourceURL: privateURL))
        try require(privateBrowser && state.draft.title == "質問" && state.draft.tags["notes"] == ["ai"] &&
                    state.draft.urls["url"] == privateURL.absoluteString &&
                    containsInOrder(writer.bodyEditor.string, ["あなた", "質問", "ChatGPT", "回答"]),
                    "Browser copy lost the private ChatGPT link or speaker")
        let aiBrowser = await writer.importConversation(.fullText("User:\n問い\nModel:\n答え", sourceURL: aiURL))
        try require(aiBrowser && state.draft.urls["url"] == aiURL.absoluteString &&
                    containsInOrder(writer.bodyEditor.string, ["あなた", "問い", "Google AI Studio", "答え"]),
                    "The file-free AI Studio flow lost the origin or speaker")
        let widget = """
        # 貼り付けの題名

        <grid columns={2}>
          <card gap={1}>
            <caption>指標</caption>
            <title>123件</title>
          </card>
        </grid>
        引用のついた文<Cite refs={["turn1search1"]}/>
        \u{0060}<card gap={1}>\u{0060}

        ~~~xml
        <card><title>コード例</title></card>
        ~~~
        """
        let cleaned = try await ConversationImport.prepare(.fullText(widget))
        let widgetText = conversationText(cleaned.blocks)
        try require(cleaned.title == "貼り付けの題名" && widgetText.contains("指標 — 123件") &&
                    widgetText.contains("引用のついた文") && !widgetText.contains("<grid") &&
                    !widgetText.contains("turn1search1") && widgetText.contains("<card gap={1}>") &&
                    cleaned.blocks.contains { $0["type"] as? String == "code" &&
                        conversationText([$0]).contains("<card><title>コード例</title></card>") },
                    "Shared widget cleanup damaged visible text, title or code samples")
        print("PASS: AppKit import titles and AI tag, link and layout preservation, widget cleanup and cancellation")
    }

    private static func verifyGoogleSelection() async throws {
        let header = "メイン コンテンツにスキップユーザー補助ヘルプ\nAI モード\nすべて\n動画\nショート動画\nもっと見る\nPRO\n\n"
        let text = header + """
        風のしくみ
        風について
        見出し
        資料を読む
        画像タイトル
        +3
        参照先
        重複する抜粋...
        例を挙げて
        海風
        パーソナライズなしで試す
        例を挙げて
        陸風
        パーソナライズなしで試す
        前のプロンプトにスキップする
        """
        let html = """
        <nav>PRO</nav><div data-dvz-sf="aim">
        <div data-rfsp="1">風のしくみ</div>
        <div data-container-id="main-col"><p>風について</p><div role="heading">見出し</div>
        <ol><li><strong>資料</strong>を<a href="https://example.org/read">読む</a></li></ol>
        <img alt="画像タイトル"><button>参照先 +3</button>
        <a aria-label="参照先" href="https://example.org/source"></a></div>
        <div data-container-id="rhs-col"><a href="https://example.org/source">参照先</a>重複する抜粋...</div></div>
        <div data-dvz-sf="aim"><div data-rfsp="1">例を挙げて</div><div data-container-id="main-col">
        <p>海風</p><button>パーソナライズなしで試す</button></div></div>
        <div data-dvz-sf="aim"><div data-rfsp="1">例を挙げて</div><div data-container-id="main-col">
        <p>陸風</p><button>パーソナライズなしで試す</button></div></div>
        """
        let result = try await ConversationImport.prepare(.fullText(text, html: html))
        let visible = conversationText(result.blocks)
        try require(result.title == "風のしくみ" && result.summary.contains("3往復") &&
                    containsInOrder(visible, ["あなた", "風のしくみ", "Google AI モード", "風について", "見出し",
                                              "資料を読む", "例を挙げて", "海風", "例を挙げて", "陸風"]) &&
                    !["出典", "参照先", "画像タイトル", "PRO", "+3", "抜粋", "パーソナライズ", "スキップ"].contains(where: visible.contains) &&
                    conversationLinks(result.blocks).isEmpty &&
                    result.blocks.contains { $0["type"] as? String == "numbered_list_item" },
                    "Search paste lost repeated questions, links or lists, or included browser chrome")
        let more = try await ConversationImport.prepare(.fullText(text + "\n末尾も大切", html: html))
        try require(conversationText(more.blocks).contains("末尾も大切"), "Incomplete HTML dropped the tail")
        let plain = header + "問い\n最初の答え\n\n\n\n+3\n\n出典A\n資料A\n概要...\n\n続きを教えて\n続きの答え\nパーソナライズなしで試す\n前のプロンプトにスキップする"
        let fallback = try await ConversationImport.prepare(.fullText(plain))
        try require(containsInOrder(conversationText(fallback.blocks), ["あなた", "問い", "AI", "最初の答え",
                    "あなた", "続きを教えて", "AI", "続きの答え"]) &&
                    !conversationText(fallback.blocks).contains("出典A") && !conversationText(fallback.blocks).contains("資料A") &&
                    !conversationText(fallback.blocks).contains("ショート動画"), "Search plain fallback lost text")
        print("PASS: Google AI Mode whole-page paste, repeated turns, source and link removal and fallback")
    }

    @MainActor static func verifyClipboardFormatting(root: URL) async throws {
        try await verifyGoogleSelection()
        let studio = root.appendingPathComponent("direct-studio.json")
        let sample = """
        {"title":"単独の対話","chunkedPrompt":{"chunks":[{"role":"user","text":"質問"},
        {"role":"model","isThought":true,"text":"非表示"},{"role":"model","text":"回答"}]}}
        """
        try sample.write(to: studio, atomically: true, encoding: .utf8)
        let direct = try await ConversationImport.prepare(.aiStudio(url: nil, file: studio, remember: false))
        try require(direct.title == "単独の対話" && direct.url == nil && direct.aiStudioBookmark == nil &&
                    containsInOrder(conversationText(direct.blocks), ["質問", "Google AI Studio", "回答"]) &&
                    !conversationText(direct.blocks).contains("非表示"), "Direct Studio file needs no URL or bookmark")

        let state = try Self.state(root: root.appendingPathComponent("clipboard-format"))
        let writer = WriterWindow(state: state)
        let html = """
        <h2>You said:</h2><p>記録して</p>
        <h2>Claude:</h2><h3>概要</h3><p>先頭 <strong>重要</strong><br><a href="/guide">公式資料</a></p>
        <ul><li>確認項目</li></ul><pre>let x = 1
          let y = 2</pre><p>末尾</p>
        """
        let text = "You said:\n記録して\nClaude:\n概要\n先頭 重要\n公式資料\n確認項目\nlet x = 1\n  let y = 2\n末尾"
        let origin = URL(string: "https://example.org/chat")!
        let imported = await writer.importConversation(.fullText(text, html: html, base: origin))
        try require(imported, "HTML conversation import failed: " + state.status)
        let payload = try PagePayload.bodyWithImages(state.draft)
        try require(containsInOrder(conversationText(payload), ["あなた", "記録して", "Claude", "概要", "公式資料", "末尾"]) &&
                    conversationLinks(payload) == ["https://example.org/guide"] &&
                    payload.map { $0["type"] as? String }.contains("bulleted_list_item") &&
                    payload.contains { $0["type"] as? String == "code" && conversationText([$0]).contains("  let y = 2") },
                    "Browser HTML lost the visible conversation, heading, list, link, or code indentation")

        let ambiguous = try await ConversationImport.prepare(.fullText("質問: 読みやすさ\n回答: 原文の記録"))
        try require(conversationText(ambiguous.blocks).contains("質問: 読みやすさ") &&
                    !ambiguous.blocks.contains { $0["type"] as? String == "heading_2" },
                    "Ordinary text was mistaken for a conversation")
        let partial = try await ConversationImport.prepare(.fullText("根拠を読む\n\n末尾も残す",
            html: "<p><a href='https://example.org/source'>根拠を読む</a></p>"))
        try require(conversationText(partial.blocks).contains("末尾も残す") &&
                    conversationLinks(partial.blocks) == ["https://example.org/source"],
                    "Incomplete HTML overwrote plain text or lost a unique citation")
        let oneAnswer = try await ConversationImport.prepare(.fullText("結論\n確認する",
            html: "<h3>結論</h3><ul><li><a href='https://example.org/check'>確認する</a></li></ul>"))
        try require(oneAnswer.blocks.map { $0["type"] as? String } == ["heading_3", "bulleted_list_item"] &&
                    conversationText(oneAnswer.blocks) == "結論\n確認する", "Selected answer gained a speaker or lost formatting")

        let googleCopy = """
        用語の意味は？

        この文章はどんな用語かについて十分な長さで説明した最初の回答です。
        AI は不正確な情報を表示することがあるため、生成された回答を再確認するようにしてください
        •
        参考文献A
        資料名A
        要約A
        すべて表示

        次の例は？

        ここには次に調べた具体的な事例について十分な長さの説明が続いています。
        AI は不正確な情報を表示することがあるため、生成された回答を再確認するようにしてください
        •
        参考文献B
        資料名B
        要約B
        すべて表示
        """
        let googleHTML = "<p><a href='https://example.org/a'>資料名A</a></p><p><a href='https://example.org/b'>資料名B</a></p>"
        let google = try await ConversationImport.prepare(.fullText(googleCopy, html: googleHTML))
        try require(containsInOrder(conversationText(google.blocks), ["あなた", "用語の意味は？", "AI", "最初の回答",
                                                                      "あなた", "次の例は？", "AI", "具体的な事例"]) &&
                    conversationLinks(google.blocks).isEmpty && !conversationText(google.blocks).contains("資料名") &&
                    !conversationText(google.blocks).contains("すべて表示"),
                    "Google AI Mode lost questions or kept references")

        let window = writer.window!
        window.orderFrontRegardless()
        writer.addConversation()
        guard let sheet = window.attachedSheet, let start = sheet.contentView else {
            throw CheckFailure.failed("Could not show full-text sheet")
        }
        func find<T: NSView>(_ type: T.Type, in view: NSView, where matches: (T) -> Bool) -> T? {
            if let control = view as? T, matches(control) { return control }
            if let document = (view as? NSScrollView)?.documentView,
               let result = find(type, in: document, where: matches) { return result }
            for child in view.subviews {
                if let result = find(type, in: child, where: matches) { return result }
            }
            return nil
        }
        func manualEntry(_ start: NSView) throws {
            guard let other = find(NSPopUpButton.self, in: start, where: { _ in true }),
                  other.itemTitles.contains("AI Studioファイル…"),
                  let item = other.item(withTitle: "対話URL・テキストを入力…"), let action = item.action else {
                throw CheckFailure.failed("Missing secondary actions")
            }
            NSApp.sendAction(action, to: item.target, from: item)
        }
        try manualEntry(start)
        guard let view = sheet.contentView, let field = find(NSTextView.self, in: view, where: { _ in true }),
              let confirm = find(NSButton.self, in: view, where: { $0.title == "プレビュー" }) else {
            throw CheckFailure.failed("Could not find full-text controls")
        }
        field.string = "  "
        confirm.performClick(nil)
        for _ in 0..<100 where !confirm.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        try require(window.attachedSheet === sheet && field.string == "  " && confirm.isEnabled,
                    "A failed import discarded the pasted text or closed its sheet")
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        clipboard.declareTypes([.string, .html], owner: nil)
        clipboard.setString("再試行した本文", forType: .string)
        clipboard.setString("<p><a href='https://example.org/retry'>再試行した本文</a></p>", forType: .html)
        field.selectAll(nil)
        try require(field.readSelection(from: clipboard, type: .string), "Failed to paste from the test clipboard")
        for _ in 0..<200 where !confirm.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        try require(confirm.title == "本文に追加" && !writer.bodyEditor.string.contains("再試行した本文"),
                    "Paste did not preview, or mutated the draft before confirmation")
        guard let back = find(NSButton.self, in: view, where: { $0.title == "原文に戻る" }) else {
            throw CheckFailure.failed("No way to review the original paste")
        }
        back.performClick(nil)
        try require(field.string == "再試行した本文" && field.isEditable, "Original paste was lost on back")
        confirm.performClick(nil)
        for _ in 0..<200 where !confirm.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        confirm.performClick(nil)
        for _ in 0..<100 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(10)) }
        let afterRetry = try PagePayload.bodyWithImages(state.draft)
        try require(window.attachedSheet == nil && writer.bodyEditor.string.contains("再試行した本文") &&
                    conversationLinks(afterRetry).contains("https://example.org/retry"),
                    "A corrected rich paste did not preserve its link or close the sheet")
        writer.addConversation()
        guard let reopened = window.attachedSheet else { throw CheckFailure.failed("Missing sheet") }
        try manualEntry(reopened.contentView!)
        guard let content = reopened.contentView,
              let urlInput = find(NSTextView.self, in: content, where: { $0.isEditable }) else {
            throw CheckFailure.failed("Cannot reopen import sheet")
        }
        let privateLink = "https://gemini.google.com/app/abcd1234"
        clipboard.declareTypes([.string], owner: nil)
        clipboard.setString(privateLink, forType: .string)
        try require(urlInput.readSelection(from: clipboard, type: .string), "No URL paste")
        guard let next = find(NSButton.self, in: content, where: { $0.title == "本文を貼り付ける" }) else {
            throw CheckFailure.failed("Private URL was not recognized")
        }
        next.performClick(nil)
        try require(urlInput.string.isEmpty, "URL was treated as the conversation text")
        window.endSheet(reopened, returnCode: .cancel)
        window.orderOut(nil)
        print("PASS: clipboard HTML, formatted Notion body, partial HTML fallback, ordinary prose, and sheet retry")
    }

    @MainActor static func verifyArticleTagAndSendButton(root: URL) async throws {
        OfflineProtocol.propertyRecallSchema = true
        defer { OfflineProtocol.propertyRecallSchema = false }
        let state = try Self.state(root: root.appendingPathComponent("article-tag-and-send"))
        await state.sync()
        let writer = WriterWindow(state: state)
        func sendButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == "送信" { return button }
            return view.subviews.lazy.compactMap { sendButton(in: $0) }.first
        }
        guard let view = writer.window?.contentView, let button = sendButton(in: view) else {
            throw CheckFailure.failed("Could not find send button")
        }
        try require(!button.isEnabled && button.bezelColor == nil, "Empty draft had a blue send button")
        state.draft.title = "送信できる下書き"
        writer.update()
        try require(button.isEnabled && button.bezelColor == .systemBlue, "Ready send button was not blue")
        state.busy = true
        writer.update()
        try require(!button.isEnabled && button.bezelColor == nil, "Busy send button was blue")
        state.busy = false

        let url = URL(string: "https://example.org/article")!
        let article = try WebClip.Prepared(title: "記事", blocks: MarkdownBody.blocks("記事の本文"))
        state.draft.tags = ["reference": ["character"]]
        await state.addWebContent(.selection("", base: nil, fallback: "記録"), prepare: { _, _, _ in article }) { _ in }
        try require(state.draft.tags["reference"] == ["character"], "Plain HTML paste applied the article tag")
        for _ in 0..<2 {
            await state.addWebContent(.article(url), prepare: { _, _, _ in article }) { _ in }
        }
        let reloaded = try Self.state(root: state.store.root)
        try require(reloaded.draft.tags["reference"] == ["character", "web"],
                    "Article tag duplicated, replaced other tags, or was not saved")
        print("PASS: article default tag, other tags retained, and blue send button only when ready")
    }

    @MainActor static func verifyLiveWidgets(_ address: URL, root: URL) async throws {
        OfflineProtocol.conversationSchema = true
        defer { OfflineProtocol.conversationSchema = false }
        let state = try Self.state(root: root.appendingPathComponent("live-widgets"))
        await state.sync()
        let writer = WriterWindow(state: state)
        let imported = await writer.importConversation(.url(address))
        let preview = writer.bodyEditor.string
        try require(imported && !state.draft.title.isEmpty && state.draft.tags["notes"] == ["ai"] &&
                    state.draft.urls["url"] == address.absoluteString && preview.contains(" — ") &&
                    !preview.contains("<grid") && !preview.contains("<card") && !preview.contains("<Cite") &&
                    !preview.contains("<box") && !preview.contains("<row"),
                    "Live conversation left markup or lost visible values and metadata")
        OfflineProtocol.pageStatus = 200
        await state.submit()
        let payload = try conversationJSON(OfflineProtocol.pagePayload ?? Data())
        let children = payload["children"] as? [[String: Any]] ?? []
        try require(state.draft.isEmpty && conversationText(children).contains(" — ") &&
                    !conversationLinks(children).isEmpty, "Live widget data or source links were lost on send")
        print("PASS: live ChatGPT share rendered card text, title, AI tag, source URL and clickable citations in mock Notion request")
    }

    @MainActor static func verifyConversationSamples(_ args: [String], root: URL) async throws {
        guard (5...6).contains(args.count), let share = URL(string: args[0]), let personal = URL(string: args[1]),
              let aiStudio = URL(string: args[2]) else {
            throw CheckFailure.failed("Supply a shared URL, private URL, AI Studio URL, AI Studio file and full-page text")
        }
        OfflineProtocol.conversationSchema = true
        defer { OfflineProtocol.conversationSchema = false }

        func context(_ name: String) async throws -> (AppState, WriterWindow) {
            let state = try Self.state(root: root.appendingPathComponent(name, isDirectory: true))
            await state.sync()
            state.draft.title = "テスト用の既存タイトル"
            state.draft.body = "残す本文"
            return (state, WriterWindow(state: state))
        }

        func outgoing(_ state: AppState, expectedURL: URL?) throws -> [[String: Any]] {
            let delivery = try PagePayload.prepare(draft: state.draft, schema: state.visibleSchema, destination: TestDestination.target)
            let request = try conversationJSON(delivery.create)
            let properties = request["properties"] as? [String: [String: Any]]
            try require(properties?["url"]?["url"] as? String == expectedURL?.absoluteString, "URL property changed")
            return try ([delivery.create] + delivery.continuation).flatMap {
                try conversationJSON($0)["children"] as? [[String: Any]] ?? []
            }
        }

        let (chatState, chatWriter) = try await context("live-chat")
        let shared = await chatWriter.importConversation(.url(share))
        try require(shared, "Live shared page import: " + chatState.status)
        let shareBlocks = try outgoing(chatState, expectedURL: share)
        let shareText = conversationText(shareBlocks)
        try require(containsInOrder(shareText, ["残す本文", "あなた", "ChatGPT"]) &&
                    containsInOrder(chatWriter.bodyEditor.string, ["残す本文", "あなた", "ChatGPT"]) &&
                    chatState.draft.title == "テスト用の既存タイトル", "Live share lost author order or appended data")
        print("PASS: live ChatGPT shared URL through AppKit preview and outgoing URL/body (\(shareBlocks.count) blocks)")

        let beforePrivate = chatState.draft
        let privateOpened = await chatWriter.importConversation(.url(personal))
        if privateOpened {
            let privateBlocks = try outgoing(chatState, expectedURL: personal)
            try require(conversationText(privateBlocks).contains("ChatGPT"), "Private URL lost the transcript")
            print("PASS: private URL also returned a readable transcript")
        } else {
            try require(chatState.draft == beforePrivate && chatState.status.contains("貼り付け欄"),
                        "Private link failure did not preserve the draft or give instructions")
            print("PASS: app session could not read the private URL; the draft survived and fallback was offered")
        }

        let (aiState, aiWriter) = try await context("live-ai-studio")
        let file = URL(fileURLWithPath: args[3])
        let aiImported = await aiWriter.importConversation(.aiStudio(url: aiStudio, file: file, remember: true))
        try require(aiImported, "AI Studio file import: " + aiState.status)
        let aiBlocks = try outgoing(aiState, expectedURL: aiStudio)
        let aiSpeakers = aiBlocks.filter { $0["type"] as? String == "heading_2" }.map { conversationText([$0]) }
            .filter { ["あなた", "Google AI Studio"].contains($0) }
        try require(aiSpeakers == ["あなた", "Google AI Studio", "あなた", "Google AI Studio"] &&
                    containsInOrder(aiWriter.bodyEditor.string, ["あなた", "Google AI Studio", "あなた", "Google AI Studio"]),
                    "AI Studio failed to preserve the two exchanges")
        let source = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        let chunked = source?["chunkedPrompt"] as? [String: Any]
        let chunks = chunked?["chunks"] as? [[String: Any]] ?? []
        let thoughts = chunks.filter { $0["isThought"] as? Bool == true }.compactMap { $0["text"] as? String }
        let edited = conversationText(aiBlocks)
        try require(!thoughts.isEmpty && thoughts.allSatisfy { text in
            let prefix = String(text.split(separator: "\n").first?.prefix(50) ?? "")
            return prefix.isEmpty || !edited.contains(prefix)
        }, "AI Studio included a thought chunk")

        if case .aiStudio(let promptID) = try ConversationLink(aiStudio) {
            let reloaded = try Self.state(root: aiState.store.root)
            try require(reloaded.aiStudioFileCount == 1 && reloaded.aiStudioFile(for: promptID)?.path == file.path,
                        "AI Studio file link was not restored")
            try reloaded.disconnectAIStudioFiles()
            try require(reloaded.aiStudioFile(for: promptID) == nil && FileManager.default.fileExists(atPath: file.path),
                        "Disconnect deleted the original or kept the file connection")
        } else {
            throw CheckFailure.failed("AI Studio file pairing used an unsupported URL")
        }
        print("PASS: specified AI Studio file through preview and outgoing data; two exchanges; thoughts excluded; link restored and disconnected")

        let (searchState, searchWriter) = try await context("live-search-copy")
        let text = try String(contentsOfFile: args[4], encoding: .utf8)
        let searchImported = await searchWriter.importConversation(.fullText(text))
        try require(searchImported, "Google Search full-page text import: " + searchState.status)
        let searchBlocks = try outgoing(searchState, expectedURL: nil)
        let searchText = conversationText(searchBlocks)
        let preview = searchWriter.bodyEditor.string
        let sourceCards = searchBlocks.filter { $0["type"] as? String == "bulleted_list_item" && conversationText([$0]).contains(" — ") }
        let speakers = searchBlocks.filter { $0["type"] as? String == "heading_2" }.map { conversationText([$0]) }
            .filter { ["あなた", "AI"].contains($0) }
        try require(speakers == ["あなた", "AI", "あなた", "AI"] && sourceCards.isEmpty &&
                    !searchText.contains("（出典") && !preview.contains("（出典") &&
                    containsInOrder(preview, ["あなた", "AI", "あなた", "AI"]) &&
                    !searchText.contains("メイン コンテンツにスキップ") && !searchText.contains("AI モードの回答が作成されました"),
                    "Google Search copy lost turns or retained controls or source cards")
        if args.count == 6 {
            let approved = try String(contentsOfFile: args[5], encoding: .utf8)
            let prototypeText = conversationText(try MarkdownBody.blocks(approved))
            func words(_ value: String) -> [Substring] { value.split(whereSeparator: \.isWhitespace) }
            try require(words(conversationText(Array(searchBlocks.dropFirst()))) == words(prototypeText),
                        "The full sample changed text or order compared with the approved prototype")
        }
        print("PASS: full Google Search sample keeps two exchanges and omits citation cards")
    }

    private static func sharedConversationFixture() throws -> String {
        func message(_ role: String, _ parts: [Any], hidden: Bool = false) -> [String: Any] {
            ["message": ["author": ["role": role], "recipient": "all",
                         "metadata": ["is_visually_hidden_from_conversation": hidden], "content": ["parts": parts]]]
        }
        let widget = "\u{E200}poll\u{E202}{\"question\":\"投票の質問\",\"options\":[{\"label\":\"選択肢A\"}],\"internal\":\"INTERNAL_ONLY\"}\u{E201}"
        let timeline = [
            message("user", ["質問の本文"]),
            message("assistant", ["INTERNAL_ONLY"], hidden: true),
            message("assistant", ["### 元の見出し\n- 一番目\n- [二番目](https://example.com/second)", widget,
                                  ["alt_text": "画像の説明", "asset_pointer": "INTERNAL_ONLY"], "動画の補足"])
        ]
        var table: [Any] = []
        func reference(_ value: Any) -> Int {
            let index = table.count
            table.append(NSNull())
            if let fields = value as? [String: Any] {
                var record: [String: Int] = [:]
                for (key, entry) in fields { record["_" + String(reference(key))] = reference(entry) }
                table[index] = record
            } else if let items = value as? [Any] {
                table[index] = items.map(reference)
            } else {
                table[index] = value
            }
            return index
        }
        let conversation: [String: Any] = ["linear_conversation": timeline, "title": "共有対話のタイトル"]
        _ = reference(["loaderData": ["routes/share.fixture": ["serverResponse": ["data": conversation]]]])
        let data = try JSONSerialization.data(withJSONObject: table)
        let argument = try JSONEncoder().encode(String(decoding: data, as: UTF8.self))
        return "<script>window.__reactRouterContext.streamController.enqueue(\"[]\");</script>" +
            "<script>window.__reactRouterContext.streamController.enqueue(" + String(decoding: argument, as: UTF8.self) + ");</script>"
    }

    private static func containsInOrder(_ text: String, _ pieces: [String]) -> Bool {
        var suffix = text[...]
        for piece in pieces {
            guard let found = suffix.range(of: piece) else { return false }
            suffix = suffix[found.upperBound...]
        }
        return true
    }

    private static func conversationJSON(_ data: Data) throws -> [String: Any] {
        guard let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CheckFailure.failed("Conversation payload is not a JSON object")
        }
        return fields
    }

    private static func conversationRuns(_ block: [String: Any]) -> [[String: Any]] {
        let type = block["type"] as? String ?? ""
        let content = block[type] as? [String: Any]
        return (content?["rich_text"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? [String: Any] }
    }

    private static func conversationText(_ blocks: [[String: Any]]) -> String {
        blocks.map { conversationRuns($0).compactMap { $0["content"] as? String }.joined() }.joined(separator: "\n")
    }

    private static func conversationLinks(_ blocks: [[String: Any]]) -> [String] {
        blocks.flatMap(conversationRuns).compactMap { ($0["link"] as? [String: String])?["url"] }
    }
}
