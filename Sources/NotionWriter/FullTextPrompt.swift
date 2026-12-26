import AppKit

@MainActor final class FullTextPrompt {
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 440),
                                styleMask: [.titled], backing: .buffered, defer: false)
    private let scroll = NSScrollView()
    private let instruction = NSTextField(wrappingLabelWithString: "")
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private let input = FullTextInput()
    private let cancel = NSButton()
    private let confirm = NSButton()
    private let browserButton = NSButton()
    private let safariButton = NSButton()
    private var capture: SafariConversation?
    var readConversation: (URL?) throws -> SafariConversation = SafariConversation.capture
    private let fileButton = NSButton()
    private let sourceActions = NSStackView()
    private var browserURL: URL?
    private var fileSelection: (() -> Void)?
    private var onImport: ((ConversationImport.Source) async -> String?)?
    private var importing = false

    init() {
        panel.title = "全文を取り込む"
        instruction.textColor = .secondaryLabelColor
        feedback.textColor = .secondaryLabelColor
        feedback.isHidden = true
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        input.frame = NSRect(x: 0, y: 0, width: 444, height: 180)
        input.minSize = NSSize(width: 0, height: 160)
        input.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = input
        input.isVerticallyResizable = true
        input.autoresizingMask = [.width]
        input.textContainer?.widthTracksTextView = true
        input.isRichText = false
        input.allowsUndo = true
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.font = .systemFont(ofSize: 14)
        input.textContainerInset = NSSize(width: 7, height: 7)
        input.setAccessibilityLabel("コピーした内容")

        cancel.title = "キャンセル"
        cancel.target = self
        cancel.action = #selector(cancelImport)
        cancel.keyEquivalent = "\u{1B}"
        confirm.title = "取り込む"
        confirm.target = self
        confirm.action = #selector(confirmImport)
        confirm.keyEquivalent = "\r"
        confirm.keyEquivalentModifierMask = [.command]
        let buttons = NSStackView(views: [cancel, confirm])
        buttons.spacing = 8
        browserButton.title = "ブラウザで開く"
        browserButton.target = self
        browserButton.action = #selector(openBrowser)
        fileButton.title = "保存ファイルを選ぶ"
        fileButton.target = self
        fileButton.action = #selector(chooseFile)
        safariButton.title = "Safariから取得"
        safariButton.target = self
        safariButton.action = #selector(fetchSafari)
        safariButton.toolTip = "Gemini・Google AI Studio・ChatGPTの選択中のタブを読み取ります"
        sourceActions.addArrangedSubview(safariButton)
        sourceActions.orientation = .horizontal
        sourceActions.addArrangedSubview(browserButton)
        sourceActions.addArrangedSubview(fileButton)
        sourceActions.spacing = 8
        let stack = NSStackView(views: [instruction, sourceActions, scroll, feedback, buttons])
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        guard let view = panel.contentView else { return }
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -18),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            instruction.widthAnchor.constraint(equalTo: stack.widthAnchor),
            feedback.widthAnchor.constraint(equalTo: stack.widthAnchor),
            sourceActions.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160)
        ])
        panel.initialFirstResponder = input
    }

    func show(in window: NSWindow, url: URL? = nil, chooseFile: (() -> Void)? = nil,
              readSafari: Bool = false, onImport: @escaping (ConversationImport.Source) async -> String?) {
        capture = nil
        input.string = ""
        input.clipboardFormatting = nil
        input.undoManager?.removeAllActions(withTarget: input)
        feedback.isHidden = true
        self.onImport = onImport
        browserURL = url
        fileSelection = chooseFile
        instruction.stringValue = url == nil ? "Safariで対話を開いて取得するか、コピーした文章を貼り付けてください。"
            : "Safariでこの対話を開いて取得するか、コピーした文章を貼り付けてください。"
        browserButton.isHidden = url == nil
        fileButton.isHidden = chooseFile == nil
        window.beginSheet(panel) { [weak self] result in
            guard let self else { return }
            self.capture = nil
            self.input.string = ""
            self.input.clipboardFormatting = nil
            self.onImport = nil
            let selectFile = self.fileSelection
            self.fileSelection = nil
            self.browserURL = nil
            if result == .continue { selectFile?() }
        }
        panel.makeFirstResponder(input)
        if readSafari { fetchSafari() }
    }

    @objc private func fetchSafari() {
        guard !importing, !input.hasMarkedText() else { return }
        if input.string.isEmpty { capture = nil }
        if !input.string.isEmpty && input.string != capture?.text {
            feedback.stringValue = "入力した文章を保護するため、欄を空にしてから取得してください。"
            feedback.isHidden = false
            return
        }
        feedback.isHidden = false
        feedback.stringValue = "Safariの対話を読み取り中…"
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        do {
            let result = try readConversation(browserURL)
            capture = result
            input.string = result.text
            input.clipboardFormatting = nil
            input.undoManager?.removeAllActions()
            input.setSelectedRange(NSRange(location: 0, length: 0))
            input.scrollToBeginningOfDocument(nil)
            feedback.stringValue = result.summary
        } catch {
            feedback.stringValue = error.localizedDescription
        }
        feedback.isHidden = false
        panel.makeFirstResponder(input)
    }

    @objc private func openBrowser() {
        if let browserURL { NSWorkspace.shared.open(browserURL) }
    }
    @objc private func chooseFile() {
        if !importing { panel.sheetParent?.endSheet(panel, returnCode: .continue) }
    }
    @objc private func cancelImport() {
        if !importing { panel.sheetParent?.endSheet(panel, returnCode: .cancel) }
    }
    @objc private func confirmImport() {
        guard !importing, !input.hasMarkedText(), let onImport, let parent = panel.sheetParent else { return }
        let text = input.string
        let formatting = input.clipboardFormatting.flatMap { $0.text == text ? $0 : nil }
        let source: ConversationImport.Source
        if let capture, capture.text == text {
            source = .safari(capture)
        } else {
            source = .fullText(text, sourceURL: capture?.url ?? browserURL, html: formatting?.html, base: formatting?.base)
        }
        setImporting(true)
        feedback.isHidden = true
        Task {
            let error = await onImport(source)
            setImporting(false)
            if let error {
                feedback.stringValue = error
                feedback.isHidden = false
                panel.makeFirstResponder(input)
            } else {
                parent.endSheet(panel, returnCode: .OK)
            }
        }
    }

    private func setImporting(_ value: Bool) {
        importing = value
        input.isEditable = !value
        confirm.isEnabled = !value
        confirm.title = value ? "取り込み中…" : "取り込む"
        cancel.isEnabled = !value
        fileButton.isEnabled = !value
        safariButton.isEnabled = !value
        browserButton.isEnabled = !value
    }
}

/// Keep the HTML from a whole-field paste while its visible text still matches.
/// Edits and partial pastes make the text in the field authoritative.
private final class FullTextInput: NSTextView {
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
        return true
    }
}
