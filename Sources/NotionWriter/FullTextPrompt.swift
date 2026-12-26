import AppKit
import NotionWriterCore

@MainActor final class FullTextPrompt: NSObject, NSTextViewDelegate {
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 610, height: 492),
                                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    private let scroll = NSScrollView()
    private let instruction = NSTextField(wrappingLabelWithString: "")
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private let input = FullTextInput()
    private let preview = NSTextView()
    private let cancel = NSButton()
    private let confirm = NSButton()
    private let back = NSButton()
    private let browserButton = NSButton()
    private let safariButton = NSButton()
    private let fileButton = NSButton()
    private let sourceActions = NSStackView()
    private var browserURL: URL?
    private var savedFile: ((String) -> URL?)?
    private var onImport: ((ConversationImport.Source) async -> String?)?
    private var prepared: ConversationImport.Prepared?
    private var preparing: Task<Void, Never>?
    private var importing = false
    var readConversation: (URL?) throws -> SafariConversation = SafariConversation.capture

    private let launcher = NSView()
    private let editor = NSView()
    private let primary = NSButton()
    private let pasteButton = NSButton()
    private let other = NSPopUpButton(frame: .zero, pullsDown: true)
    private let hint = NSTextField(wrappingLabelWithString: "")
    private var atStart: Bool { panel.contentView === launcher }
    var clipboard: () -> NSPasteboard = { .general }

    private func buildLauncher() {
        primary.title = "Safariから取得"
        primary.target = self
        primary.action = #selector(fetchSafari)
        primary.bezelStyle = .rounded
        primary.controlSize = .large
        primary.font = .systemFont(ofSize: 16, weight: .semibold)
        primary.image = NSImage(systemSymbolName: "safari", accessibilityDescription: nil)
        primary.imagePosition = .imageLeading
        primary.imageHugsTitle = true
        primary.keyEquivalent = "\r"
        primary.bezelColor = .controlAccentColor
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 12)
        hint.alignment = .center
        hint.preferredMaxLayoutWidth = 354
        pasteButton.title = "貼り付け"
        pasteButton.bezelStyle = .rounded
        pasteButton.target = self
        pasteButton.action = #selector(pasteFromClipboard)
        pasteButton.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
        pasteButton.imagePosition = .imageLeading
        pasteButton.keyEquivalent = "v"
        pasteButton.keyEquivalentModifierMask = [.command]
        pasteButton.toolTip = "コピーした対話や共有URLを貼り付けます（⌘V）"
        other.addItem(withTitle: "その他")
        for (label, action) in [("対話URL・テキストを入力…", #selector(showInput)),
                                ("AI Studioファイル…", #selector(chooseFile))] {
            let item = NSMenuItem(title: label, action: action, keyEquivalent: "")
            item.target = self
            other.menu?.addItem(item)
        }
        let close = NSButton(title: "キャンセル", target: self, action: #selector(cancelImport))
        close.keyEquivalent = "\u{1B}"
        let row = NSStackView(views: [pasteButton, other, NSView(), close])
        row.spacing = 8
        let stack = NSStackView(views: [primary, hint, row])
        stack.orientation = .vertical
        stack.spacing = 9
        stack.setCustomSpacing(18, after: hint)
        stack.translatesAutoresizingMaskIntoConstraints = false
        launcher.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: launcher.topAnchor, constant: 20),
            stack.leadingAnchor.constraint(equalTo: launcher.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: launcher.trailingAnchor, constant: -20),
            primary.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hint.widthAnchor.constraint(equalTo: stack.widthAnchor),
            row.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    private func showLauncher() {
        prepared = nil
        preview.string = ""
        panel.initialFirstResponder = primary
        panel.contentMinSize = .zero
        panel.contentView = launcher
        setBusy(false)
        message("Gemini・Google AI Studio・ChatGPT の選択中のタブ")
        panel.makeFirstResponder(primary)
    }

    private func expand() {
        guard atStart else { return }
        panel.contentView = editor
        panel.setContentSize(NSSize(width: 610, height: 492))
        panel.contentMinSize = NSSize(width: 510, height: 360)
    }

    @objc private func pasteFromClipboard() {
        guard atStart, preparing == nil, !importing else { return }
        let board = clipboard()
        guard board.availableType(from: [.string]) != nil else {
            message("コピーした文章がありません。本文をコピーしてから貼り付けてください。")
            return
        }
        showInput()
        input.selectAll(nil)
        if !input.readSelection(from: board, type: .string) {
            message("貼り付けられませんでした。もう一度コピーしてください。")
        }
    }

    override init() {
        super.init()
        panel.title = "対話を取り込む"
        buildLauncher()
        panel.appearance = NSAppearance(named: .aqua)
        instruction.font = .systemFont(ofSize: 14, weight: .medium)
        feedback.textColor = .secondaryLabelColor
        feedback.font = .systemFont(ofSize: 12)
        feedback.isHidden = true
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        for field in [input, preview] {
            field.frame = NSRect(x: 0, y: 0, width: 540, height: 180)
            field.minSize = NSSize(width: 0, height: 140)
            field.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            field.isVerticallyResizable = true
            field.autoresizingMask = [.width]
            field.textContainer?.widthTracksTextView = true
            field.font = .systemFont(ofSize: 14)
            field.textContainerInset = NSSize(width: 12, height: 10)
        }
        input.isRichText = false
        input.allowsUndo = true
        input.delegate = self
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.setAccessibilityLabel("コピーした内容、または対話のURL")
        input.wholePaste = { [weak self] in self?.didPaste() }
        preview.isEditable = false
        preview.setAccessibilityLabel("取り込みプレビュー")
        scroll.documentView = input

        func configure(_ button: NSButton, _ title: String, _ action: Selector, _ symbol: String? = nil) {
            button.title = title
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
            if let symbol {
                button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                button.imagePosition = .imageLeading
            }
        }
        configure(cancel, "キャンセル", #selector(cancelImport))
        cancel.keyEquivalent = "\u{1B}"
        configure(confirm, "プレビュー", #selector(confirmImport))
        confirm.keyEquivalent = "\r"
        confirm.keyEquivalentModifierMask = [.command]
        configure(back, "戻る", #selector(goBack), "chevron.backward")
        configure(browserButton, "ブラウザで開く", #selector(openBrowser))
        configure(fileButton, "AI Studioファイル…", #selector(chooseFile), "doc")
        configure(safariButton, "Safariから取得", #selector(fetchSafari), "safari")
        safariButton.toolTip = "Gemini・Google AI Studio・ChatGPTの選択中のタブを読み取ります"
        sourceActions.orientation = .horizontal
        [safariButton, fileButton, browserButton].forEach { sourceActions.addArrangedSubview($0) }
        sourceActions.spacing = 8
        let spacer = NSView()
        let buttons = NSStackView(views: [back, spacer, cancel, confirm])
        buttons.spacing = 8
        let stack = NSStackView(views: [instruction, sourceActions, scroll, feedback, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let view = editor
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            instruction.widthAnchor.constraint(equalTo: stack.widthAnchor),
            feedback.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140)
        ])
    }

    func show(in window: NSWindow, savedFile: ((String) -> URL?)? = nil,
              onImport: @escaping (ConversationImport.Source) async -> String?) {
        self.savedFile = savedFile
        self.onImport = onImport
        resetField()
        showLauncher()
        window.beginSheet(panel) { [weak self] _ in
            guard let self else { return }
            self.preparing?.cancel()
            self.preparing = nil
            self.prepared = nil
            self.resetField()
            self.preview.string = ""
            self.browserURL = nil
            self.savedFile = nil
            self.onImport = nil
        }
    }

    private func resetField() {
        input.string = ""
        input.clipboardFormatting = nil
        input.undoManager?.removeAllActions(withTarget: input)
    }

    private var typedURL: URL? {
        guard browserURL == nil, input.string.utf8.count < 8192,
              let url = PagePayload.bookmarkURL(input.string.trimmingCharacters(in: .whitespacesAndNewlines)),
              (try? ConversationLink(url)) != nil else { return nil }
        return url
    }

    @objc private func showInput() {
        expand()
        prepared = nil
        preview.string = ""
        scroll.documentView = input
        browserButton.isHidden = browserURL == nil
        back.isHidden = false
        back.title = browserURL == nil ? "戻る" : "URLに戻る"
        instruction.stringValue = browserURL == nil ? "対話の全文や共有URLを貼り付け　⌘V" : "この対話をSafariで開くか、コピーした本文を貼り付けてください"
        setBusy(false)
        updateInput()
        panel.makeFirstResponder(input)
    }

    func textDidChange(_ notification: Notification) {
        if !importing && prepared == nil && preparing == nil { updateInput() }
    }

    private func updateInput() {
        let link = (browserURL ?? typedURL).flatMap { try? ConversationLink($0) }
        let studio: Bool
        if case .aiStudio = link { studio = true } else { studio = false }
        sourceActions.isHidden = link == nil
        fileButton.isHidden = !studio
        let available = input.string.isEmpty || typedURL != nil
        safariButton.isEnabled = available
        fileButton.isEnabled = available
        confirm.title = typedURL == nil ? "プレビュー" : "URLから取得"
        if let url = browserURL {
            message("元の対話　" + (url.host ?? ""))
        } else if let link {
            switch link {
            case .chatGPTShared: message("ChatGPTの公開共有ページから取得します。")
            case .aiStudio:
                confirm.title = "ファイルを確認"
                message("登録済みのファイルを確認します。保存ファイルの選択もできます。")
            default:
                confirm.title = "本文を貼り付ける"
                message("Safariから取得するか、次の画面でコピーした本文を貼り付けてください。")
            }
        } else {
            message("Google 検索のAI モードは、ページ全体を ⌘A → ⌘C でコピーできます。")
        }
    }

    private func message(_ text: String) {
        if atStart {
            hint.stringValue = text
            let size = NSSize(width: 400, height: 126 + ceil(hint.intrinsicContentSize.height))
            panel.contentMinSize = .zero
            panel.setContentSize(size)
            panel.contentMinSize = size
            return
        }
        feedback.stringValue = text
        feedback.isHidden = text.isEmpty
    }

    private func didPaste() {
        guard typedURL == nil, !input.string.isEmpty, preparing == nil, !importing else { return }
        preparePaste()
    }

    private func preparePaste() {
        let text = input.string
        let formatting = input.clipboardFormatting.flatMap { $0.text == text ? $0 : nil }
        prepare(.fullText(text, sourceURL: browserURL, html: formatting?.html, base: formatting?.base))
    }

    private func prepare(_ source: ConversationImport.Source, detail: String? = nil) {
        setBusy(true)
        message("内容を確認しています…")
        preparing = Task { [weak self] in
            do {
                let result = try await ConversationImport.prepare(source)
                guard let self, !Task.isCancelled, panel.sheetParent != nil else { return }
                preparing = nil
                expand()
                prepared = result
                preview.textStorage?.setAttributedString(MarkdownPreview.render(result.blocks, font: .systemFont(ofSize: 14), transcript: true))
                scroll.documentView = preview
                preview.setSelectedRange(NSRange(location: 0, length: 0))
                preview.scrollToBeginningOfDocument(nil)
                sourceActions.isHidden = true
                instruction.stringValue = "取り込みプレビュー"
                message(detail ?? result.summary)
                back.title = input.string.isEmpty || typedURL != nil ? "戻る" : "原文に戻る"
                back.isHidden = false
                confirm.title = "本文に追加"
                setBusy(false)
                panel.makeFirstResponder(preview)
            } catch {
                guard let self, !Task.isCancelled else { return }
                preparing = nil
                if atStart { setBusy(false) } else { showInput() }
                if let url = typedURL { bindURL(url) }
                message(error.localizedDescription)
            }
        }
    }

    private func bindURL(_ url: URL) {
        browserURL = url
        resetField()
        showInput()
    }

    @objc private func fetchSafari() {
        guard !importing, preparing == nil, !input.hasMarkedText(), input.string.isEmpty || typedURL != nil else { return }
        message("Safariの対話を読み取り中…")
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        do {
            let capture = try readConversation(browserURL ?? typedURL)
            prepare(.safari(capture), detail: capture.summary)
        } catch { message(error.localizedDescription) }
    }

    @objc private func openBrowser() {
        if let browserURL { NSWorkspace.shared.open(browserURL) }
    }

    @objc private func chooseFile() {
        guard preparing == nil, !importing, input.string.isEmpty || typedURL != nil else { return }
        let url = browserURL ?? typedURL
        let picker = NSOpenPanel()
        picker.title = "Google AI Studioの対話ファイル"
        picker.prompt = "プレビュー"
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.beginSheetModal(for: panel) { [weak self] result in
            guard result == .OK, let self, let file = picker.url else { return }
            prepare(.aiStudio(url: url, file: file, remember: url != nil))
        }
    }

    @objc private func goBack() {
        if browserURL == nil && input.string.isEmpty {
            showLauncher()
        } else if prepared != nil {
            showInput()
        } else if let url = browserURL, input.string.isEmpty {
            browserURL = nil
            input.string = url.absoluteString
            showInput()
            input.selectAll(nil)
        } else {
            message("入力した文章を保護するため、欄を空にしてから戻ってください。")
        }
    }

    @objc private func cancelImport() {
        guard !importing else { return }
        preparing?.cancel()
        panel.sheetParent?.endSheet(panel, returnCode: .cancel)
    }

    @objc private func confirmImport() {
        guard !importing, preparing == nil, !input.hasMarkedText(), let onImport, let parent = panel.sheetParent else { return }
        guard let prepared else {
            guard let url = typedURL, let link = try? ConversationLink(url) else { preparePaste(); return }
            switch link {
            case .chatGPTShared: prepare(.url(url))
            case .aiStudio(let id):
                if let file = savedFile?(id) { prepare(.aiStudio(url: url, file: file, remember: false)) }
                else { bindURL(url) }
            case .chatGPTPrivate, .gemini: bindURL(url)
            }
            return
        }
        importing = true
        setBusy(true)
        Task {
            let error = await onImport(.prepared(prepared))
            importing = false
            setBusy(false)
            if let error { message(error) }
            else { parent.endSheet(panel, returnCode: .OK) }
        }
    }

    private func setBusy(_ value: Bool) {
        [primary, pasteButton, other].forEach { $0.isEnabled = !value }
        input.isEditable = !value
        confirm.isEnabled = !value
        cancel.isEnabled = !importing
        back.isEnabled = !value
        sourceActions.arrangedSubviews.compactMap { $0 as? NSButton }.forEach { $0.isEnabled = !value }
    }
}

/// Keep the HTML from a whole-field paste while its visible text still matches.
/// Edits and partial pastes make the text in the field authoritative.
private final class FullTextInput: NSTextView {
    var wholePaste: (() -> Void)?
    var clipboardFormatting: (text: String, html: String, base: URL?)?

    override func readSelection(from clipboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let replacesAll = selectedRange() == NSRange(location: 0, length: (string as NSString).length)
        let html = replacesAll ? clipboard.string(forType: .html) : nil
        let plain = clipboard.string(forType: .string)
        let base = WebResource.url(clipboard.string(forType: .URL))
        guard super.readSelection(from: clipboard, type: type) else { return false }
        if let html, let plain, string == plain, html.utf8.count <= 6 * 1024 * 1024 {
            clipboardFormatting = (string, html, base)
        } else {
            clipboardFormatting = nil
        }
        if replacesAll { wholePaste?() }
        return true
    }
}
