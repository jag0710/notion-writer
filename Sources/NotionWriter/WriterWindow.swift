import AppKit
import UniformTypeIdentifiers
import NotionWriterCore

final class FlippedDocumentView: NSView { override var isFlipped: Bool { true } }
class WriterTextView: NSTextView {
    var placeholder = "タイトルを入力…"
    var importImageFiles: (([URL]) -> Void)?
    var importImageData: ((Data) -> Void)?
    var tab: ((Bool) -> Void)?
    var save: (() -> Void)?
    var dismiss: (() -> Void)?
    var compositionChanged: (() -> Void)?
    let editHistory = UndoManager()

    func resetEditHistory() {
        breakUndoCoalescing()
        editHistory.removeAllActions()
    }

    func changeEditHistory(redo: Bool) {
        guard isEditable, !hasMarkedText() else { return }
        breakUndoCoalescing()
        if redo {
            if editHistory.canRedo { editHistory.redo() }
        } else if editHistory.canUndo {
            editHistory.undo()
        }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        compositionChanged?()
    }

    override func unmarkText() {
        super.unmarkText()
        compositionChanged?()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty {
            (placeholder as NSString).draw(at: NSPoint(x: textContainerInset.width, y: textContainerInset.height), withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 20), .foregroundColor: NSColor(white: 0.65, alpha: 1)])
        }
    }
    override func paste(_ sender: Any?) {
        guard !ImageTransfer.accept(.general, files: importImageFiles, data: importImageData) else { return }
        super.paste(sender)
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        ImageTransfer.canRead(sender.draggingPasteboard) ? .copy : super.draggingEntered(sender)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        ImageTransfer.accept(sender.draggingPasteboard, files: importImageFiles, data: importImageData) || super.performDragOperation(sender)
    }
    override func keyDown(with event: NSEvent) {
        if !hasMarkedText() {
            if event.keyCode == 48 { tab?(event.modifierFlags.contains(.shift)); return }
            if event.keyCode == 53 { dismiss?(); return }
        }
        super.keyDown(with: event)
    }
}
final class TitleEditor: WriterTextView, NSLayoutManagerDelegate {
    var lineSpacing: CGFloat = 0 {
        didSet {
            guard lineSpacing != oldValue, let layoutManager, let textStorage else { return }
            layoutManager.invalidateLayout(forCharacterRange: NSRange(location: 0, length: textStorage.length),
                                           actualCharacterRange: nil)
        }
    }

    func layoutManager(_ layoutManager: NSLayoutManager, lineSpacingAfterGlyphAt glyphIndex: Int,
                       withProposedLineFragmentRect rect: NSRect) -> CGFloat {
        lineSpacing
    }
}

final class WriterPanel: NSPanel {
    var save: (() -> Void)?
    var tabCommand: ((String) -> Void)?
    var closeProperties: (() -> Bool)?

    func handlePropertyEscape(_ event: NSEvent, responder: NSResponder?) -> Bool {
        guard event.type == .keyDown, event.keyCode == 53, attachedSheet == nil,
              event.modifierFlags.intersection(Shortcut.commandModifiers).isEmpty,
              (responder as? NSTextView)?.hasMarkedText() != true else { return false }
        return closeProperties?() == true
    }
    var clearShortcut: (() -> Shortcut)?
    var clear: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    func performClearShortcut(_ event: NSEvent, responder: NSResponder?) -> Bool {
        guard clearShortcut?().matches(event) == true else { return false }
        if !event.isARepeat, (responder as? NSTextView)?.hasMarkedText() != true { clear?() }
        return true
    }

    private func performHistoryShortcut(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(Shortcut.commandModifiers)
        guard attachedSheet == nil, let editor = firstResponder as? WriterTextView,
              modifiers == .command || modifiers == [.command, .shift],
              event.charactersIgnoringModifiers?.lowercased() == "z" else { return false }
        editor.changeEditHistory(redo: modifiers.contains(.shift))
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if performClearShortcut(event, responder: firstResponder) || performHistoryShortcut(event) { return true }
        if attachedSheet == nil, event.modifierFlags.intersection(Shortcut.commandModifiers) == .command,
           let key = event.charactersIgnoringModifiers?.lowercased(), ["t", "w"].contains(key) {
            if !event.isARepeat && (firstResponder as? NSTextView)?.hasMarkedText() != true { tabCommand?(key) }
            return true
        }
        if Shortcut.send.matches(event) {
            if (firstResponder as? NSTextView)?.hasMarkedText() != true { save?() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if handlePropertyEscape(event, responder: firstResponder) { return }
        if event.type == .keyDown, performClearShortcut(event, responder: firstResponder) || performHistoryShortcut(event) { return }
        super.sendEvent(event)
    }
}
@MainActor final class WriterWindow: NSWindowController, NSWindowDelegate, NSTextViewDelegate, NSTextFieldDelegate {
    let state: AppState
    private var titleToPropertiesSpacing: CGFloat { 3 * state.display.scale }
    let titleEditor = TitleEditor()
    let bodyEditor = BodyEditor()
    let properties = stack(.vertical, spacing: 0)
    let status = label("", size: 11, color: .secondaryLabelColor)
    private let sendButton = NSButton(title: "送信", target: nil, action: nil)
    let tabBar = DraftTabBar()
    let tabsButton = QuietButton(title: "タブ", target: nil, action: nil)
    private let recover = QuietButton(title: "", target: nil, action: nil)
    let undoBatch = QuietButton(title: "元に戻す", target: nil, action: nil)
    private var batchID: UUID?
    private var tabBarHeight: NSLayoutConstraint!
    private var barHeight: CGFloat { tabBar.isHidden ? 0 : 25 * state.display.scale }
    private var currentTab: UUID?
    private var positions: [UUID: (expanded: Bool, title: NSRange, body: NSRange)] = [:]
    var openSettings: (() -> Void)?
    let settingsButton = QuietButton(title: "", target: nil, action: nil)
    private let clearButton = NSButton(title: "入力をクリア", target: nil, action: nil)
    let pendingButton = NSButton(title: "保存結果を確認…", target: nil, action: nil)
    let bodyButton = QuietButton(title: "本文を追加", target: nil, action: nil)
    let bodyScroll = NSScrollView()
    private var bodyExpanded = false
    private var bodyHeight: NSLayoutConstraint!
    private var loadedBody: String?
    private var loadedBlocks: Data?
    private var loadedFormat: BodyFormat?
    private var loadedFont: NSFont?
    private var loadedImages: [String] = []
    private var loadedDraftRevision = 0
    private var resettingDraft = false
    private var bodyLoadError: String?
    let imageButton = QuietButton(title: "画像を追加", target: nil, action: nil)
    private let articleButton = QuietButton(title: "記事を取り込む", target: nil, action: nil)
    private let videoButton = QuietButton(title: "動画を取り込む", target: nil, action: nil)
    private let conversationButton = QuietButton(title: "対話を取り込む", target: nil, action: nil)
    private lazy var articlePrompt = ImportURLPrompt(title: "記事を取り込む", instruction: "公開記事のURLを入力してください。", fieldLabel: "記事のURL")
    private lazy var videoPrompt = ImportURLPrompt(title: "動画を取り込む", instruction: "YouTubeの動画URLを入力してください。", fieldLabel: "動画のURL")
    private lazy var fullTextPrompt = FullTextPrompt()
    let imageCount = label("", size: 11, color: .secondaryLabelColor)
    private let imageSizeWarning = label("5MB以上の画像が含まれています", size: 11,
                                         color: NSColor(srgbRed: 0.56, green: 0.31, blue: 0.08, alpha: 1))
    private let thumbnailScroll = NSScrollView()
    private let thumbnailStrip = NSView()
    private var thumbnailHeight: NSLayoutConstraint!
    private var thumbnailIDs: [String] = []
    private var thumbnailScale: CGFloat = 0
    var tagRows: [TagRow] = []
    private lazy var recentPropertiesRow: TagRow = {
        let row = TagRow(source: .recent { [weak self] in
            guard let self else { return [] }
            let schema = state.visibleSchema
            return state.recentPropertyInputs.map { (input: $0, summary: $0.summary(in: schema)) }
        }, display: state.display)
        row.activated = { [weak self] in self?.focusProperty(0) }
        row.move = { [weak self] back in self?.focusProperty(back ? -1 : 1) }
        row.exitToTitle = { [weak self] in self?.focusTitle() }
        row.recall = { [weak self] input, mode in self?.applyRecentPropertyInput(input, mode: mode) }
        row.saveRequested = { [weak self] in self?.submit() }
        return row
    }()
    private var propertyPickers: [TagRow] { [recentPropertiesRow] + tagRows }
    var urlFields: [NSTextField] = []
    var renderedSchema: Schema?
    var renderedDisplay: DisplayPreferences?
    var previousApp: NSRunningApplication?
    let propertiesButton = QuietButton(title: "プロパティを表示", target: nil, action: nil)
    private let propertySection = stack(.vertical, spacing: 4)
    private let propertyList = stack(.vertical, spacing: 4)
    let propertyPages = NSPopUpButton()
    private var rowsPerPage = 0
    private var firstPropertyIndex = 0
    var titleHeight: NSLayoutConstraint!
    var rootStack: NSStackView!
    private var fittingContent = false
    private var preferredWidth: CGFloat = 980
    private var minimumWidth: NSLayoutConstraint!
    private var scaledConstraints: [(NSLayoutConstraint, CGFloat)] = []
    private var scaledStacks: [(NSStackView, CGFloat)] = []
    init(state: AppState) {
        self.state = state
        preferredWidth = state.display.writerWidth(available: NSScreen.main?.visibleFrame.width ?? 1200)
        let panel = WriterPanel(contentRect: NSRect(x: 0, y: 0, width: preferredWidth, height: 500), styleMask: [.borderless,.resizable], backing: .buffered, defer: false)
        panel.title = "Notion Writer"; panel.titleVisibility = .hidden; panel.titlebarAppearsTransparent = true; panel.backgroundColor = .clear; panel.isOpaque = false; panel.hasShadow = true; panel.isMovableByWindowBackground = true; panel.appearance = NSAppearance(named: .aqua); panel.isReleasedWhenClosed = false; panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true; panel.level = .floating; panel.collectionBehavior = [.moveToActiveSpace,.fullScreenAuxiliary]
        panel.minSize = NSSize(width: preferredWidth, height: 260)
        super.init(window: panel); panel.delegate = self
        panel.save = { [weak self] in self?.submit() }
        panel.tabCommand = { [weak self] key in
            if key == "t" { self?.newTab() } else { self?.hide() }
        }
        panel.closeProperties = { [weak self] in
            guard let self, self.state.propertiesExpanded else { return false }
            self.collapseProperties()
            return true
        }
        panel.clearShortcut = { state.clearShortcut }
        panel.clear = { [weak self] in self?.clearInput() }
        let root = scaledStack(stack(.vertical, spacing: 10)); rootStack = root; root.translatesAutoresizingMaskIntoConstraints = false
        let content = WriterCardView(); content.importFiles = { [weak self] urls in self?.importImages(urls) }
        content.importData = { [weak self] data in self?.importImageData(data) }; content.wantsLayer = true; content.layer?.backgroundColor = NSColor.white.cgColor; content.layer?.cornerRadius = 14; content.layer?.borderWidth = 1; content.layer?.borderColor = NSColor(white: 0.9, alpha: 1).cgColor; content.layer?.masksToBounds = true; panel.contentView = content; content.addSubview(root)
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        tabBar.clearAll.target = self
        tabBar.clearAll.action = #selector(requestClearAll)
        tabBar.move = { [weak self] source, destination in
            guard let self, self.window?.attachedSheet == nil,
                  (self.window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
            do { try self.state.moveTab(from: source, to: destination) }
            catch { self.showError(error) }
        }
        tabBar.select = { [weak self] index in self?.switchTab(index) }
        content.addSubview(tabBar)
        tabBarHeight = tabBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([tabBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                                     tabBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                                     tabBar.bottomAnchor.constraint(equalTo: content.bottomAnchor), tabBarHeight])
        minimumWidth = content.widthAnchor.constraint(greaterThanOrEqualToConstant: preferredWidth); minimumWidth.isActive = true
        NSLayoutConstraint.activate([scaledConstraint(root.topAnchor.constraint(equalTo: content.topAnchor, constant: 20)),scaledConstraint(root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24)),scaledConstraint(root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24))])
        let titleScroll = editorScroll(titleEditor); titleHeight = titleScroll.heightAnchor.constraint(equalToConstant: 80); titleHeight.isActive = true
        titleEditor.layoutManager?.delegate = titleEditor
        titleEditor.setAccessibilityLabel("文章（Notionのタイトル）"); titleEditor.string = state.draft.title
        titleEditor.tab = { [weak self] back in
            guard let self else { return }
            focusProperty(back ? propertyPickers.count + urlFields.count - 1 : 0)
        }
        titleEditor.dismiss = { [weak self] in self?.hide() }
        titleEditor.compositionChanged = { [weak self] in
            guard let self, !resettingDraft else { return }
            fitContent()
            titleEditor.scrollRangeToVisible(titleEditor.selectedRange())
        }
        root.addArrangedSubview(titleScroll); titleScroll.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        properties.translatesAutoresizingMaskIntoConstraints = false
        propertiesButton.target = self
        propertiesButton.action = #selector(toggleProperties)
        propertiesButton.imagePosition = .imageLeading
        propertiesButton.imageHugsTitle = true
        propertySection.addArrangedSubview(propertiesButton)
        propertySection.addArrangedSubview(propertyList)
        propertyList.widthAnchor.constraint(equalTo: propertySection.widthAnchor).isActive = true
        propertyList.addArrangedSubview(properties)
        properties.widthAnchor.constraint(equalTo: propertyList.widthAnchor).isActive = true
        propertyPages.setAccessibilityLabel("プロパティの表示範囲")
        propertyPages.controlSize = .small
        propertyPages.target = self
        propertyPages.action = #selector(changePropertyPage)
        propertyPages.isHidden = true
        propertyList.addArrangedSubview(propertyPages)
        root.addArrangedSubview(propertySection)
        propertySection.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        let actions = scaledStack(stack(.horizontal, spacing: 16))
        for (button, action) in [(bodyButton, #selector(toggleBody)), (imageButton, #selector(addImages)),
                                 (articleButton, #selector(addArticle)), (videoButton, #selector(addVideo)),
                                 (conversationButton, #selector(addConversation))] {
            button.target = self
            button.action = action
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
            actions.addArrangedSubview(button)
        }
        actions.addArrangedSubview(imageCount)
        imageCount.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        actions.addArrangedSubview(imageSizeWarning)
        root.addArrangedSubview(actions); actions.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        configureEditor(bodyEditor)
        bodyEditor.drawsBackground = false
        bodyEditor.importImageFiles = { [weak self] urls in
            guard let self else { return }
            importImages(urls, at: NSMaxRange(bodyEditor.selectedRange()))
        }
        bodyEditor.importImageData = { [weak self] data in
            guard let self else { return }
            importImageData(data, at: NSMaxRange(bodyEditor.selectedRange()))
        }
        bodyEditor.importWebContent = { [weak self] source, range in self?.importWebContent(source, replacing: range) }
        bodyEditor.placeholder = "本文を入力…"
        bodyEditor.setAccessibilityLabel("本文")
        bodyEditor.importsGraphics = false
        bodyEditor.tab = { [weak self] back in
            guard let self else { return }
            if back { focusProperty(propertyPickers.count + urlFields.count - 1) }
            else { focusTitle() }
        }
        bodyEditor.dismiss = { [weak self] in self?.hide() }
        bodyScroll.documentView = bodyEditor
        bodyScroll.hasVerticalScroller = true
        bodyScroll.autohidesScrollers = true
        bodyScroll.borderType = .noBorder
        bodyHeight = bodyScroll.heightAnchor.constraint(equalToConstant: 130)
        bodyHeight.isActive = true
        bodyScroll.isHidden = !bodyExpanded
        root.addArrangedSubview(bodyScroll)
        bodyScroll.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        thumbnailScroll.borderType = .noBorder
        thumbnailScroll.drawsBackground = false
        thumbnailScroll.hasHorizontalScroller = true
        thumbnailScroll.scrollerStyle = .overlay
        thumbnailScroll.autohidesScrollers = true
        thumbnailScroll.documentView = thumbnailStrip
        thumbnailScroll.setAccessibilityLabel("本文の画像（挿入順）")
        thumbnailHeight = scaledConstraint(thumbnailScroll.heightAnchor.constraint(equalToConstant: 46))
        thumbnailHeight.isActive = true
        root.addArrangedSubview(thumbnailScroll)
        thumbnailScroll.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        status.maximumNumberOfLines = 3
        status.lineBreakMode = .byWordWrapping
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        root.addArrangedSubview(status)
        status.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        let footer = scaledStack(stack(.horizontal, spacing: 10))
        footer.distribution = .fill
        sendButton.target = self
        sendButton.action = #selector(saveClicked)
        sendButton.bezelStyle = .rounded
        footer.addArrangedSubview(sendButton)
        scaledConstraint(sendButton.widthAnchor.constraint(equalToConstant: 120)).isActive = true
        tabsButton.target = self
        tabsButton.action = #selector(toggleTabs)
        tabsButton.imagePosition = .imageLeading
        tabsButton.imageHugsTitle = true
        footer.addArrangedSubview(tabsButton)
        recover.target = self
        recover.action = #selector(restoreLegacy)
        undoBatch.target = self
        undoBatch.action = #selector(undoClearAll)
        for button in [recover, undoBatch] {
            button.isHidden = true
            button.contentTintColor = .systemBlue
            footer.addArrangedSubview(button)
        }
        pendingButton.target = self
        pendingButton.action = #selector(resolvePending)
        pendingButton.bezelStyle = .rounded
        footer.addArrangedSubview(pendingButton)
        let footerSpace = NSView()
        footerSpace.setContentHuggingPriority(.defaultLow, for: .horizontal)
        footer.addArrangedSubview(footerSpace)
        clearButton.target = self
        clearButton.action = #selector(clearInput)
        clearButton.bezelStyle = .rounded
        footer.addArrangedSubview(clearButton)
        settingsButton.target = self
        settingsButton.action = #selector(settingsClicked)
        settingsButton.imagePosition = .imageOnly
        settingsButton.toolTip = "設定を開く"
        settingsButton.setAccessibilityLabel("設定を開く")
        scaledConstraint(settingsButton.widthAnchor.constraint(equalToConstant: 24)).isActive = true
        scaledConstraint(settingsButton.heightAnchor.constraint(equalToConstant: 24)).isActive = true
        footer.addArrangedSubview(settingsButton)
        root.addArrangedSubview(footer)
        footer.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        panel.contentMinSize = NSSize(width: preferredWidth, height: 260); panel.setContentSize(NSSize(width: preferredWidth,height: 480)); panel.initialFirstResponder = titleEditor; update(); panel.setContentSize(NSSize(width: preferredWidth, height: 480)); fitContent(); panel.center()
    }
    required init?(coder: NSCoder) { fatalError() }
    private func scaledConstraint(_ constraint: NSLayoutConstraint) -> NSLayoutConstraint {
        let base = constraint.constant; scaledConstraints.append((constraint, base)); constraint.constant = base * state.display.scale
        return constraint
    }
    private func scaledStack(_ view: NSStackView) -> NSStackView {
        let base = view.spacing; scaledStacks.append((view, base)); view.spacing = base * state.display.scale
        return view
    }
    private func applyDisplayLayout() {
        guard let window, let content = window.contentView else { return }
        fittingContent = true
        let scale = state.display.scale
        for (constraint, base) in scaledConstraints { constraint.constant = base * scale }
        for (view, base) in scaledStacks { view.spacing = base * scale }
        if let titleScroll = titleEditor.enclosingScrollView {
            rootStack.setCustomSpacing(titleToPropertiesSpacing, after: titleScroll)
        }
        content.layer?.cornerRadius = 14 * scale
        preferredWidth = state.display.writerWidth(available: (window.screen ?? NSScreen.main)?.visibleFrame.width ?? 1200)
        minimumWidth.constant = preferredWidth
        window.contentMinSize = NSSize(width: preferredWidth, height: 180 * scale)
        window.setContentSize(NSSize(width: preferredWidth, height: window.frame.height))
        window.isMovable = !state.display.fixedPosition
        window.isMovableByWindowBackground = !state.display.fixedPosition
        for editor in [titleEditor, bodyEditor] { editor.textContainerInset = NSSize(width: 0, height: 3 * scale) }
        let actionSymbol = NSImage.SymbolConfiguration(pointSize: 12 * scale, weight: .regular)
        imageButton.image = NSImage(systemSymbolName: "photo.badge.plus", accessibilityDescription: nil)?.withSymbolConfiguration(actionSymbol)
        articleButton.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)?.withSymbolConfiguration(actionSymbol)
        videoButton.image = NSImage(systemSymbolName: "play.rectangle", accessibilityDescription: nil)?.withSymbolConfiguration(actionSymbol)
        conversationButton.image = NSImage(systemSymbolName: "bubble.left.and.bubble.right", accessibilityDescription: nil)?.withSymbolConfiguration(actionSymbol)
        tabsButton.image = NSImage(systemSymbolName: "square.on.square", accessibilityDescription: nil)?
            .withSymbolConfiguration(actionSymbol)
        tabsButton.font = state.display.scaledFont(size: 11)
        recover.font = tabsButton.font
        undoBatch.font = tabsButton.font
        settingsButton.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "設定")?
            .withSymbolConfiguration(.init(pointSize: 15 * scale, weight: .regular))
        let footerFont = state.display.scaledFont(size: 11)
        for field in [status, imageCount, imageSizeWarning] { field.font = footerFont }
        for button in [sendButton, pendingButton, clearButton] { button.font = footerFont }
        fittingContent = false
    }
    // Measure both margins from the physical screen edges. Count the menu bar
    // and Dock toward the clearance while retaining a gap from visible system UI.
    static func usableFrame(_ screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        let clearance: CGFloat = 110
        let bottom = max(visible.minY + 20, screen.frame.minY + clearance)
        let top = min(visible.maxY - 20, screen.frame.maxY - clearance)
        return NSRect(x: visible.minX, y: bottom, width: visible.width, height: top - bottom)
    }

    private func outsideVerticalBounds(_ frame: NSRect, in available: NSRect) -> Bool {
        frame.minY < available.minY - 0.5 || frame.maxY > available.maxY + 0.5
    }

    private func positionAtFixedLocation(on screen: NSScreen? = nil) {
        guard let window else { return }
        guard let target = screen ?? window.screen ?? NSScreen.main else { return }
        let visible = Self.usableFrame(target)
        let x = visible.midX - window.frame.width / 2
        let y = target.visibleFrame.midY + target.visibleFrame.height * 0.08 - window.frame.height / 2
        fittingContent = true
        window.setFrameOrigin(NSPoint(x: max(visible.minX + 16, min(x, visible.maxX - window.frame.width - 16)),
                                         y: max(visible.minY, min(y, visible.maxY - window.frame.height))))
        fittingContent = false
    }
    func windowDidMove(_ notification: Notification) {
        guard !fittingContent, !state.display.fixedPosition, let window, window.isVisible else { return }
        if let screen = window.screen, outsideVerticalBounds(window.frame, in: Self.usableFrame(screen)) {
            fitContent()
        }
        UserDefaults.standard.set(NSStringFromPoint(window.frame.origin), forKey: "writerFreeOrigin")
    }
    func configureEditor(_ editor: WriterTextView) {
        editor.allowsUndo = true
        editor.isRichText = false; editor.isAutomaticQuoteSubstitutionEnabled = false; editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false; editor.isAutomaticSpellingCorrectionEnabled = false
        editor.backgroundColor = .white; editor.textColor = NSColor(white: 0.18, alpha: 1); editor.insertionPointColor = .labelColor; editor.font = .systemFont(ofSize: 16); editor.textContainerInset = NSSize(width: 0, height: 3); editor.textContainer?.lineFragmentPadding = 0
        editor.isVerticallyResizable = true; editor.isHorizontallyResizable = false; editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true; editor.textContainer?.containerSize = NSSize(width: 580, height: CGFloat.greatestFiniteMagnitude)
        editor.minSize = .zero; editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.delegate = self
        editor.registerForDraggedTypes(editor.registeredDraggedTypes + [.fileURL,.png,.tiff])
        editor.importImageFiles = { [weak self] urls in self?.importImages(urls) }
        editor.importImageData = { [weak self] data in self?.importImageData(data) }
    }
    func editorScroll(_ editor: WriterTextView) -> NSScrollView {
        configureEditor(editor)
        let scroll = NSScrollView(); scroll.documentView = editor; scroll.hasVerticalScroller = true; scroll.borderType = .noBorder; scroll.autohidesScrollers = true
        return scroll
    }
    func show() {
        if window?.isVisible != true { bodyExpanded = false }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier { previousApp = NSWorkspace.shared.frontmostApplication }
        propertyPickers.forEach { $0.collapse() }; update(); NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(titleEditor)
        if state.display.fixedPosition {
            let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            positionAtFixedLocation(on: screen)
        } else if let origin = UserDefaults.standard.string(forKey: "writerFreeOrigin") {
            fittingContent = true; window?.setFrameOrigin(NSPointFromString(origin)); fittingContent = false
        }
        fitContent(); state.opened()
    }
    func hide() {
        propertyPickers.forEach { $0.collapse() }
        do { try state.flush() } catch { showError(error); return }
        orderOut()
    }
    private func orderOut() {
        tabBar.cancelDrag()
        window?.orderOut(nil)
        previousApp?.activate(options: [])
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { hide(); return false }
    func undoManager(for view: NSTextView) -> UndoManager? {
        (view as? WriterTextView)?.editHistory
    }

    func textDidChange(_ notification: Notification) {
        guard !resettingDraft else { return }
        if (notification.object as? NSTextView) === titleEditor {
            state.draft.title = titleEditor.string
            state.edited()
            titleEditor.needsDisplay = true
            updateFooterActions()
            fitContent()
        } else {
            syncBodyDraft()
            bodyEditor.needsDisplay = true
        }
    }
    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let id = field.identifier?.rawValue else { return }
        state.draft.urls[id] = field.stringValue
        state.edited()
        updateFooterActions()
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText(), let field = control as? NSTextField, let index = urlFields.firstIndex(of: field) else { return false }
        if selector == #selector(NSResponder.insertTab(_:)) { focusProperty(propertyPickers.count + index + 1); return true }
        if selector == #selector(NSResponder.insertBacktab(_:)) { focusProperty(propertyPickers.count + index - 1); return true }
        switch selector {
        case #selector(NSResponder.moveLeft(_:)), #selector(NSResponder.moveRight(_:)),
             #selector(NSResponder.moveBackward(_:)), #selector(NSResponder.moveForward(_:)):
            focusTitle()
            return true
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            let count = propertyPickers.count + urlFields.count
            let delta = selector == #selector(NSResponder.moveUp(_:)) ? -1 : 1
            focusProperty((propertyPickers.count + index + delta + count) % count)
            return true
        default:
            return false
        }
    }
    private func updatePropertyDisclosure() {
        let expanded = state.propertiesExpanded
        propertyList.isHidden = !expanded
        propertiesButton.title = expanded ? "プロパティを隠す" : "プロパティを表示"
        propertiesButton.image = disclosureImage(expanded)
        propertiesButton.setAccessibilityExpanded(expanded)
    }

    private func disclosureImage(_ expanded: Bool) -> NSImage? {
        NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12 * state.display.scale, weight: .regular))
    }

    @objc func toggleProperties() {
        if state.propertiesExpanded { collapseProperties(); return }
        firstPropertyIndex = 0
        state.propertiesExpanded = true
        updatePropertyDisclosure()
        fitContent()
    }

    private func collapseProperties() {
        focusTitle()
        state.propertiesExpanded = false
        updatePropertyDisclosure()
        fitContent()
        titleEditor.scrollRangeToVisible(titleEditor.selectedRange())
    }

    func focusProperty(_ index: Int) {
        let pickers = propertyPickers
        guard index >= 0, index < pickers.count + urlFields.count else {
            collapseProperties()
            return
        }
        guard titleEditor.isEditable else { return }
        pickers.forEach { $0.collapse() }
        firstPropertyIndex = index
        if !state.propertiesExpanded {
            state.propertiesExpanded = true
            updatePropertyDisclosure()
        }
        fitContent()
        if pickers.indices.contains(index) {
            pickers[index].focus()
        } else {
            window?.makeFirstResponder(urlFields[index - pickers.count])
        }
    }
    private func focusTitle() {
        propertyPickers.forEach { $0.collapse() }
        window?.makeKey()
        window?.makeFirstResponder(titleEditor)
    }

    func applyRecentPropertyInput(_ input: RecentPropertyInput, mode: RecentPropertyInput.Mode) {
        guard titleEditor.isEditable, !state.importingImages else { return }
        let available = input.available(in: state.visibleSchema)
        guard !available.tags.isEmpty else { return }
        state.draft.tags = available.applying(to: state.draft.tags, mode: mode)
        state.edited()
        update()
        focusTitle()
    }

    @objc func toggleTabs() {
        propertyPickers.forEach { $0.collapse() }
        tabBar.cancelDrag()
        tabBar.isHidden.toggle()
        update()
    }

    @objc func newTab() { changeTab { try state.selectEmptyTab() } }
    @objc private func restoreLegacy() { changeTab { try state.restoreOverflow() } }
    @objc private func undoClearAll() {
        guard let batchID, state.occupiedCount == 0 else { return }
        changeTab { try state.restore(batchID) }
    }
    @objc private func requestClearAll() {
        guard state.canClearAll, window?.attachedSheet == nil,
              (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
        propertyPickers.forEach { $0.collapse() }
        let alert = NSAlert()
        alert.messageText = "全てのタブの内容を削除しますか？"
        alert.informativeText = "入力のある\(state.occupiedCount)件を履歴にまとめて保存し、10個のタブを空にします。"
        alert.addButton(withTitle: "キャンセル").keyEquivalent = "\r"
        alert.addButton(withTitle: "すべてクリア").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        window?.makeFirstResponder(titleEditor)
        do {
            batchID = try state.clearAllTabs()
            update()
            resetAfterSave()
        } catch { showError(error) }
    }
    func switchTab(_ index: Int) {
        guard state.selectedIndex != index else { return }
        changeTab { try state.selectTab(index) }
    }
    private func changeTab(_ change: () throws -> Void) {
        guard state.canChangeTabs, window?.attachedSheet == nil,
              (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
        propertyPickers.forEach { $0.collapse() }
        window?.makeFirstResponder(titleEditor)
        do {
            let previousTab = state.selectedTabID
            try change()
            tabBar.isHidden = false
            update()
            // The change callback can run before the tab bar contributes to the final height.
            if state.display.fixedPosition && previousTab != state.selectedTabID {
                positionAtFixedLocation()
            }
        } catch { showError(error) }
    }

    func update() {
        let switched = currentTab != state.selectedTabID
        if switched {
            if let currentTab {
                positions[currentTab] = (bodyExpanded, titleEditor.selectedRange(), bodyEditor.selectedRange())
                let ids = Set(state.tabs.map(\.id))
                positions = positions.filter { ids.contains($0.key) }
                propertyPickers.forEach { $0.collapse() }
                window?.makeFirstResponder(titleEditor)
            }
            currentTab = state.selectedTabID
            bodyExpanded = positions[state.selectedTabID]?.expanded ?? false
        }
        if switched || renderedDisplay != state.display { updatePropertyDisclosure() }
        if loadedDraftRevision != state.draftRevision {
            loadedDraftRevision = state.draftRevision
            resettingDraft = true
            titleEditor.unmarkText()
            bodyEditor.unmarkText()
            window?.undoManager?.removeAllActions()
            titleEditor.resetEditHistory()
            bodyEditor.resetEditHistory()
            loadedBody = nil
            if !bodyExpanded { bodyEditor.string = "" }
            bodyLoadError = nil
            resettingDraft = false
        }
        loadBodyDraft()
        updateEditorAvailability()
        let destination = state.activeDestination?.name
        let quiet = bodyLoadError == nil && (state.status.isEmpty || (destination.map { state.status.hasPrefix($0 + " · ") } ?? false) ||
            ["プロパティを同期中…", "Notionに保存しました", "保存結果を確認しました",
             "入力をクリアしました", "未接続 · サンプルタグを表示中 · 下書きはローカル保存"].contains(state.status) ||
            state.status.hasSuffix("枚追加しました"))
        let message = bodyLoadError ?? state.status
        sendButton.toolTip = state.connection == nil ? "設定からNotionに接続してください" : nil
        status.stringValue = message
        status.toolTip = message
        status.isHidden = quiet
        pendingButton.isHidden = !state.draft.submissionPending
        updateFooterActions()
        let schema = state.visibleSchema
        if renderedSchema?.properties != schema.properties || renderedSchema?.dataSourceID != schema.dataSourceID || renderedDisplay?.overallPercent != state.display.overallPercent || renderedDisplay?.propertySize != state.display.propertySize {
            rebuildProperties(schema); renderedSchema = schema
        }
        for (row, property) in zip(tagRows, schema.tags) {
            let values = state.draft.tags[property.id] ?? []
            if row.selection != values { row.selection = values; row.refresh() }
        }
        for field in urlFields {
            let value = state.draft.urls[field.identifier!.rawValue] ?? ""
            if field.stringValue != value { field.stringValue = value }
        }
        let displayChanged = renderedDisplay != state.display
        if displayChanged {
            let needsPosition = renderedDisplay?.fixedPosition != state.display.fixedPosition || renderedDisplay?.overallPercent != state.display.overallPercent
            applyDisplayLayout()
            titleEditor.font = state.display.scaledFont(size: state.display.titleSize)
            titleEditor.lineSpacing = state.display.scaledTitleLineSpacing
            titleEditor.needsDisplay = true
            propertyPickers.forEach { $0.applyDisplay(state.display) }
            urlFields.forEach { $0.font = state.display.scaledFont(size: state.display.propertySize) }
            bodyButton.font = state.display.scaledFont(size: state.display.propertySize)
            propertiesButton.font = bodyButton.font
            imageButton.font = bodyButton.font
            articleButton.font = bodyButton.font
            videoButton.font = bodyButton.font
            conversationButton.font = bodyButton.font
            renderedDisplay = state.display
            fitContent()
            if needsPosition && state.display.fixedPosition && window?.isVisible == true { positionAtFixedLocation() }
        }
        properties.arrangedSubviews.forEach { setEnabled($0, enabled: titleEditor.isEditable) }
        if titleEditor.string != state.draft.title && !titleEditor.hasMarkedText() {
            titleEditor.resetEditHistory()
            titleEditor.string = state.draft.title
        }
        updateBodyPresentation()
        if switched {
            let position = positions[state.selectedTabID]
            for (editor, saved) in [(titleEditor as WriterTextView, position?.title), (bodyEditor, position?.body)] {
                let length = editor.string.utf16.count
                let range = saved.flatMap { NSMaxRange($0) <= length ? $0 : nil } ?? NSRange(location: length, length: 0)
                editor.setSelectedRange(range)
                editor.scrollRangeToVisible(range)
            }
        }
        fitContent()
    }

    private func updateEditorAvailability() {
        titleEditor.isEditable = !state.busy && !state.draft.submissionPending && !state.changingDestination
        bodyEditor.isEditable = titleEditor.isEditable && !state.importingImages && bodyLoadError == nil
        imageButton.isEnabled = bodyEditor.isEditable
        articleButton.isEnabled = bodyEditor.isEditable
        videoButton.isEnabled = titleEditor.isEditable && !state.importingImages
        conversationButton.isEnabled = bodyEditor.isEditable
    }

    private func updateFooterActions() {
        let editable = !state.busy && !state.importingImages && !state.changingDestination && !state.draft.submissionPending
        sendButton.isEnabled = editable && bodyLoadError == nil && state.connection != nil &&
            !state.draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        sendButton.bezelColor = sendButton.isEnabled ? .systemBlue : nil
        clearButton.isEnabled = state.canClearDraft
        if state.occupiedCount > 0 { batchID = nil }
        tabsButton.title = "タブ \(state.occupiedCount)/\(DraftTabs.count)"
        recover.isHidden = state.overflowCount == 0
        recover.title = "旧タブを戻す (\(state.overflowCount))"
        recover.isEnabled = state.canChangeTabs && state.vacantCount > 0
        recover.toolTip = state.vacantCount == 0 ? "空きタブが必要です" : "以前の下書きを1件、空きタブに戻します"
        undoBatch.isHidden = state.occupiedCount != 0 || batchID == nil ||
            !state.recentSends.contains { $0.id == batchID && state.canRestore($0) }
        tabsButton.toolTip = tabBar.isHidden ? "タブを表示" : "タブを隠す"
        tabsButton.contentTintColor = tabBar.isHidden ? WriterStyle.muted : .systemBlue
        tabBarHeight.constant = barHeight
        if !tabBar.isHidden { tabBar.update(state) }
    }

    func windowDidResize(_ notification: Notification) { fitContent() }
    func fitContent() {
        guard !fittingContent, let window, let content = window.contentView, let rootStack else { return }
        fittingContent = true
        defer { fittingContent = false }
        content.layoutSubtreeIfNeeded()
        let visible = (window.screen ?? NSScreen.main).map(Self.usableFrame) ?? NSRect(x: 0, y: 0, width: 1200, height: 900)
        var maximumHeight = visible.height
        let sections = rootStack.arrangedSubviews.filter { !$0.isHidden }
        let otherSections = sections.filter { $0 !== propertySection && $0 !== rootStack.arrangedSubviews.first && $0 !== bodyScroll }
        let sectionSpacing = titleToPropertiesSpacing + CGFloat(max(0, sections.count - 2)) * rootStack.spacing
        let fixedHeight = barHeight + 36 * state.display.scale + sectionSpacing + otherSections.reduce(CGFloat(0)) { $0 + $1.fittingSize.height }
        // The list stays fixed. Only the title and body share the remaining height.
        let scale = state.display.scale
        let minimumTitle = 34 * scale
        let minimumBody = bodyExpanded ? 44 * scale : 0
        // When freely placed, scroll the title before moving the user's top edge.
        if !state.display.fixedPosition && !bodyExpanded && !state.propertiesExpanded {
            let minimum = max(180 * scale, fixedHeight + minimumTitle + propertySection.fittingSize.height + 2)
            maximumHeight = min(maximumHeight, max(minimum, window.frame.maxY - visible.minY))
        }
        let available = maximumHeight - fixedHeight - 2
        if state.propertiesExpanded {
            let disclosure = propertiesButton.fittingSize.height + propertySection.spacing
            layoutPropertyPages(available: available - minimumTitle - minimumBody - disclosure)
        }
        let editorSpace = available - propertySection.fittingSize.height
        let bodyReserve = bodyExpanded ? max(minimumBody, editorSpace * 0.60) : 0
        let titleBudget = max(minimumTitle, editorSpace - bodyReserve)
        var naturalTitle: CGFloat = 34 * state.display.scale
        if let container = titleEditor.textContainer, let layout = titleEditor.layoutManager {
            layout.ensureLayout(for: container)
            // The extra line fragment includes a trailing Enter, even on an otherwise empty line.
            naturalTitle = max(34 * state.display.scale, max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY) + 8 * state.display.scale)
        }
        titleHeight.constant = min(titleBudget, naturalTitle)
        if bodyExpanded {
            bodyHeight.constant = max(minimumBody, editorSpace - titleHeight.constant)
        }
        content.layoutSubtreeIfNeeded()
        let height = min(maximumHeight, max(180 * state.display.scale, rootStack.fittingSize.height + barHeight + 36 * state.display.scale))
        let width = min(visible.width - 32, max(preferredWidth, content.bounds.width))
        let top = bodyExpanded ? visible.maxY : min(window.frame.maxY, visible.maxY)
        let x = min(max(window.frame.minX, visible.minX + 16), visible.maxX - width - 16)
        let y = max(visible.minY, top - height)
        let frame = NSRect(x: x, y: y, width: width, height: height)
        if abs(window.frame.width - width) > 0.5 || abs(window.frame.height - height) > 0.5 ||
            outsideVerticalBounds(window.frame, in: visible) {
            window.setFrame(frame, display: true)
        }
    }
    func setEnabled(_ view: NSView, enabled: Bool) {
        (view as? NSControl)?.isEnabled = enabled
        for child in view.subviews { setEnabled(child, enabled: enabled) }
    }
    @objc private func changePropertyPage() {
        guard propertyPages.indexOfSelectedItem >= 0 else { return }
        firstPropertyIndex = propertyPages.indexOfSelectedItem * rowsPerPage
        propertyPickers.forEach { $0.collapse() }
        fitContent()
    }

    // Large schemas and small screens must still expose every field without a scroll view.
    private func layoutPropertyPages(available: CGFloat) {
        let rows = properties.arrangedSubviews
        let count = rows.count
        guard count > 0 else { return }
        let height = state.display.propertyRowHeight
        let overflow = CGFloat(count) * height > available
        let menuHeight = propertyPages.intrinsicContentSize.height + propertyList.spacing
        let capacity = overflow ? max(1, Int((available - menuHeight) / height)) : count
        let page = min(firstPropertyIndex, count - 1) / capacity
        let start = page * capacity
        if capacity != rowsPerPage {
            rowsPerPage = capacity
            propertyPages.removeAllItems()
            for i in stride(from: 0, to: count, by: capacity) {
                propertyPages.addItem(withTitle: "プロパティ  \(i + 1)–\(min(i + capacity, count)) / \(count)")
            }
        }
        firstPropertyIndex = start
        if propertyPages.indexOfSelectedItem != page { propertyPages.selectItem(at: page) }
        if propertyPages.isHidden == overflow { propertyPages.isHidden = !overflow }
        for (index, row) in rows.enumerated() {
            let hidden = index < start || index >= start + capacity
            if row.isHidden != hidden { row.isHidden = hidden }
        }
    }

    func rebuildProperties(_ schema: Schema) {
        rowsPerPage = 0
        firstPropertyIndex = 0
        propertyPickers.forEach { $0.collapse() }
        for view in properties.arrangedSubviews where view !== recentPropertiesRow {
            properties.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        tagRows = []; urlFields = []
        if !properties.arrangedSubviews.contains(recentPropertiesRow) {
            properties.insertArrangedSubview(recentPropertiesRow, at: 0)
            recentPropertiesRow.widthAnchor.constraint(equalTo: properties.widthAnchor).isActive = true
        }
        for property in schema.tags {
            let index = propertyPickers.count
            let row = TagRow(property: property, selection: state.draft.tags[property.id] ?? [], display: state.display)
            row.saveRequested = { [weak self] in self?.submit() }
            row.activated = { [weak self] in self?.focusProperty(index) }
            row.exitToTitle = { [weak self] in self?.focusTitle() }
            row.layoutChanged = { [weak self] in self?.fitContent() }
            row.changed = { [weak self] values in
                guard let self else { return }
                state.draft.tags[property.id] = values
                state.edited()
                updateFooterActions()
            }
            row.move = { [weak self] back in self?.focusProperty(index + (back ? -1 : 1)) }
            properties.addArrangedSubview(row); row.widthAnchor.constraint(equalTo: properties.widthAnchor).isActive = true; tagRows.append(row)
        }
        for property in schema.urls {
            let row = stack(.horizontal, spacing: 2 * state.display.scale)
            let icon = NSImageView(); icon.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil); icon.contentTintColor = WriterStyle.muted
            icon.widthAnchor.constraint(equalToConstant: 14 * state.display.scale).isActive = true; icon.heightAnchor.constraint(equalToConstant: 16 * state.display.scale).isActive = true
            let field = NSTextField(); field.placeholderString = property.name + "を追加"; field.stringValue = state.draft.urls[property.id] ?? ""
            field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
            field.font = state.display.scaledFont(size: state.display.propertySize); field.identifier = .init(property.id); field.delegate = self
            row.addArrangedSubview(icon); row.addArrangedSubview(field); row.heightAnchor.constraint(greaterThanOrEqualToConstant: state.display.propertyRowHeight).isActive = true
            properties.addArrangedSubview(row); row.widthAnchor.constraint(equalTo: properties.widthAnchor).isActive = true
            field.trailingAnchor.constraint(equalTo: row.trailingAnchor).isActive = true; urlFields.append(field)
        }
    }
    @objc func addImages() {
        guard let window, bodyEditor.isEditable, !bodyEditor.hasMarkedText() else { return }
        propertyPickers.forEach { $0.collapse() }
        let offset = bodyExpanded ? NSMaxRange(bodyEditor.selectedRange()) : nil
        let panel = NSOpenPanel()
        panel.title = "本文に追加する画像を選択"; panel.prompt = "画像を追加"
        panel.allowedContentTypes = [.image]; panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        panel.beginSheetModal(for: window) { [weak self] result in
            if result == .OK { self?.importImages(panel.urls, at: offset) }
        }
    }

    // A click can queue work just before another tab or destination is selected.
    private func scheduleForDraft(_ work: @escaping @MainActor () async -> Void) {
        let revision = state.draftRevision
        Task {
            guard revision == state.draftRevision else { return }
            await work()
        }
    }

    func importImages(_ urls: [URL], at offset: Int? = nil) {
        guard bodyEditor.isEditable, !bodyEditor.hasMarkedText() else { return }
        loadBodyDraft(force: true)
        if bodyLoadError != nil { update(); return }
        let caret = offset ?? (bodyEditor.string as NSString).length
        scheduleForDraft { [self] in await state.addImageFiles(urls) { try insertImages($0, at: caret) } }
    }

    func importImageData(_ data: Data, at offset: Int? = nil) {
        guard bodyEditor.isEditable, !bodyEditor.hasMarkedText() else { return }
        loadBodyDraft(force: true)
        if bodyLoadError != nil { update(); return }
        let caret = offset ?? (bodyEditor.string as NSString).length
        scheduleForDraft { [self] in await state.addImageData(data) { try insertImages($0, at: caret) } }
    }

    @objc private func addVideo() {
        guard let window, window.attachedSheet == nil, videoButton.isEnabled,
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
        propertyPickers.forEach { $0.collapse() }
        videoPrompt.show(in: window) { [weak self] url in
            self?.scheduleForDraft { [weak self] in
                guard let self else { return }
                await self.state.addVideo(url) { !self.titleEditor.hasMarkedText() }
            }
        }
    }

    @objc private func addArticle() {
        guard let window, window.attachedSheet == nil, bodyEditor.isEditable,
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
        propertyPickers.forEach { $0.collapse() }
        articlePrompt.show(in: window) { [weak self] url in
            guard let self else { return }
            loadBodyDraft(force: true)
            if bodyLoadError != nil { update(); return }
            let end = NSRange(location: (bodyEditor.string as NSString).length, length: 0)
            importWebContent(.article(url), replacing: end)
        }
    }

    private func importWebContent(_ source: WebClip.Source, replacing range: NSRange) {
        guard bodyEditor.isEditable, !bodyEditor.hasMarkedText() else { return }
        let previousBody = bodyEditor.string
        scheduleForDraft { [self] in
            await state.addWebContent(source) { content in
                guard bodyEditor.string == previousBody else {
                    throw WriterError.validation("本文が変わりました。もう一度貼り付けてください。")
                }
                let byID = Dictionary(uniqueKeysWithValues: content.images.map { ($0.id, $0) })
                let fragment = MarkdownPreview.render(content.blocks, font: bodyEditor.baseFont) { [self] id in
                    byID[id].map { bodyEditor.imageFragment($0, root: state.store.root, size: imagePreviewSize) }
                }
                bodyEditor.isEditable = true
                guard bodyEditor.insertWebBlocks(fragment, replacing: range) else {
                    throw WriterError.validation("取り込んだ内容を本文に挿入できませんでした。")
                }
                if case .article(let url) = source {
                    fillArticleProperties(title: content.title, url: url)
                }
                fitContent()
            }
        }
    }

    private func fillArticleProperties(title: String?, url: URL) {
        if let title, !titleEditor.hasMarkedText(),
           state.draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            state.draft.title = title
        }
        if let property = state.sourceURLProperty,
           (state.draft.urls[property.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            state.draft.urls[property.id] = url.absoluteString
        }
    }

    @objc func addConversation() {
        guard let window, window.attachedSheet == nil, bodyEditor.isEditable,
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
        propertyPickers.forEach { $0.collapse() }
        let revision = state.draftRevision
        fullTextPrompt.show(in: window) { [weak self] source in
            guard let self else { return "入力画面を開き直してください。" }
            guard state.draftRevision == revision else { return "下書きが変わりました。元のタブを確認してください。" }
            let inserted = await importConversation(source)
            return inserted ? nil : state.status
        }
    }

    @discardableResult
    func importConversation(_ source: ConversationImport.Source,
                            loadChat: @escaping @Sendable (ConversationLink) async throws -> Transcript = { try await ChatShare.load($0) }) async -> Bool {
        guard bodyEditor.isEditable, !bodyEditor.hasMarkedText() else { return false }
        loadBodyDraft(force: true)
        guard bodyLoadError == nil else { return false }
        let previous = bodyEditor.string
        let inserted = await state.addConversation(source, loadChat: loadChat) { prepared, commit in
            guard bodyEditor.string == previous else {
                throw WriterError.validation("本文が変わりました。もう一度取り込んでください。")
            }
            let fragment = MarkdownPreview.render(prepared.blocks, font: bodyEditor.baseFont, transcript: true)
            let end = NSRange(location: previous.utf16.count, length: 0)
            bodyEditor.isEditable = true
            resettingDraft = true
            defer { resettingDraft = false }
            guard try bodyEditor.insertWebBlocks(fragment, replacing: end, beforeChange: { [self] storage in
                let document = BodyDocument.read(storage)
                var next = state.draft
                next.body = storage.string
                next.bodyFormat = .markdown
                next.formattedBody = try JSONSerialization.data(withJSONObject: document.blocks, options: [.sortedKeys])
                next.usesTranscriptLayout = true
                if !titleEditor.hasMarkedText(), next.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    next.title = prepared.title
                }
                if let url = prepared.url, let property = state.sourceURLProperty {
                    next.urls[property.id] = url.absoluteString
                }
                try commit(next)
            }) else {
                throw WriterError.validation("取り込んだ内容を本文に追加できませんでした。")
            }
            loadedBody = state.draft.body
            loadedBlocks = state.draft.formattedBody
            loadedFormat = state.draft.bodyFormat
            bodyExpanded = true
            updateBodyPresentation()
            if window?.isKeyWindow == true {
                window?.makeFirstResponder(bodyEditor)
                bodyEditor.scrollRangeToVisible(end)
            }
        }
        update()
        return inserted
    }

    private var imagePreviewSize: NSSize {
        let scale = state.display.scale
        let width = (window?.contentView?.bounds.width ?? preferredWidth) - 60 * scale
        return NSSize(width: max(80, min(540 * scale, width)), height: 360 * scale)
    }

    private func insertImages(_ images: [DraftImage], at caret: Int) throws {
        bodyEditor.isEditable = true
        guard bodyEditor.insertImages(images, at: caret, root: state.store.root, size: imagePreviewSize) else {
            throw WriterError.validation("画像を本文に挿入できませんでした。")
        }
        if bodyExpanded, window?.isKeyWindow == true {
            window?.makeFirstResponder(bodyEditor)
            bodyEditor.scrollRangeToVisible(bodyEditor.selectedRange())
        }
    }

    func resetAfterSave() {
        bodyExpanded = false
        loadBodyDraft(force: true)
        updateBodyPresentation()
        propertyPickers.forEach { $0.collapse() }
        titleEditor.setSelectedRange(NSRange(location: 0, length: 0))
        titleEditor.scrollRangeToVisible(NSRange(location: 0, length: 0))
        fitContent()
        if state.display.fixedPosition { positionAtFixedLocation() }
    }
    private func loadBodyDraft(force: Bool = false) {
        guard (bodyExpanded || force), !bodyEditor.hasMarkedText() else { return }
        let draft = state.draft
        let font = state.display.scaledFont(size: state.display.bodySize)
        let images = draft.images.map(\.id)
        guard draft.body != loadedBody || draft.formattedBody != loadedBlocks ||
              draft.bodyFormat != loadedFormat || font != loadedFont || images != loadedImages else { return }
        let previousSelection = bodyEditor.selectedRange()
        bodyEditor.baseFont = font
        bodyEditor.isRichText = true
        let plain = NSAttributedString(string: draft.body, attributes: bodyEditor.normalAttributes)
        let attributed: NSAttributedString
        do {
            if draft.bodyFormat == .markdown || !draft.images.isEmpty || draft.formattedBody != nil {
                let blocks = try PagePayload.bodyWithImages(draft)
                let byID = Dictionary(draft.images.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let image: (String) -> NSAttributedString? = { [self] id in
                    byID[id].map { bodyEditor.imageFragment($0, root: state.store.root, size: imagePreviewSize) }
                }
                attributed = draft.bodyFormat == .markdown
                    ? MarkdownPreview.render(blocks, font: font, transcript: draft.usesTranscriptLayout, image: image)
                    : BodyDocument.renderPlain(blocks, attributes: bodyEditor.normalAttributes, image: image)
            } else { attributed = plain }
            bodyLoadError = nil
        } catch {
            attributed = plain
            bodyLoadError = "本文を復元できませんでした。下書きを保護するため、本文の編集と送信を止めました。"
        }
        bodyEditor.textStorage?.setAttributedString(attributed)
        let offset = min(previousSelection.location, attributed.length)
        bodyEditor.setSelectedRange(NSRange(location: offset, length: min(previousSelection.length, attributed.length - offset)))
        bodyEditor.typingAttributes = bodyEditor.normalAttributes
        loadedBody = draft.body
        loadedBlocks = draft.formattedBody
        loadedFormat = draft.bodyFormat
        loadedFont = font
        loadedImages = images
    }
    private func syncBodyDraft() {
        guard bodyLoadError == nil, !bodyEditor.hasMarkedText() else { return }
        let raw = bodyEditor.string
        guard let storage = bodyEditor.textStorage else { return }
        let document = BodyDocument.read(storage)
        let current = Dictionary(state.draft.images.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let images = document.images.map { current[$0.id] ?? $0 }
        guard let encoded = try? JSONSerialization.data(withJSONObject: document.blocks, options: [.sortedKeys]) else {
            bodyLoadError = "本文の書式を保存できませんでした。直前の下書きを保持しました。"
            update()
            return
        }
        state.draft.body = raw
        state.draft.bodyFormat = .markdown
        state.draft.formattedBody = encoded
        state.draft.images = images
        loadedBody = raw
        loadedBlocks = encoded
        loadedFormat = .markdown
        loadedImages = images.map(\.id)
        updateBodyPresentation()
        updateFooterActions()
        state.edited()
    }

    private func updateThumbnails() {
        let images = state.draft.images
        thumbnailScroll.isHidden = bodyExpanded || images.isEmpty
        guard !thumbnailScroll.isHidden else {
            if images.isEmpty { thumbnailStrip.subviews = []; thumbnailIDs = [] }
            return
        }
        let ids = images.map(\.id)
        let scale = state.display.scale
        guard ids != thumbnailIDs || scale != thumbnailScale else { return }
        thumbnailIDs = ids
        thumbnailScale = scale
        let height = 46 * scale
        let width = 62 * scale
        let gap = 7 * scale
        let views = images.enumerated().map { index, image in
            let view = NSImageView(frame: NSRect(x: CGFloat(index) * (width + gap), y: 0, width: width, height: height))
            view.image = ImageAttachments.thumbnail(image, root: state.store.root, maximumPixels: 180) ??
                NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
            view.imageScaling = .scaleProportionallyUpOrDown
            view.wantsLayer = true
            view.layer?.cornerRadius = 5 * scale
            view.layer?.backgroundColor = WriterStyle.hover.cgColor
            view.layer?.masksToBounds = true
            view.setAccessibilityLabel("\(index + 1)枚目 " + image.name)
            view.toolTip = image.name
            return view
        }
        thumbnailStrip.subviews = views
        thumbnailStrip.setFrameSize(NSSize(width: CGFloat(views.count) * (width + gap) - gap, height: height))
        thumbnailScroll.reflectScrolledClipView(thumbnailScroll.contentView)
    }

    private func updateBodyPresentation() {
        bodyScroll.isHidden = !bodyExpanded
        let images = state.draft.images
        imageCount.stringValue = images.isEmpty ? "" : "画像\(images.count)枚"
        imageSizeWarning.isHidden = !images.contains { $0.byteCount >= ImageAttachments.freePlanWarningBytes }
        updateThumbnails()
        bodyButton.title = bodyExpanded || !state.draft.body.isEmpty || !state.draft.images.isEmpty ? "本文" : "本文を追加"
        bodyButton.image = disclosureImage(bodyExpanded)
    }
    @objc func toggleBody() {
        bodyExpanded.toggle()
        update()
        if bodyExpanded { window?.makeFirstResponder(bodyEditor) }
        else {
            window?.makeFirstResponder(titleEditor)
            if state.display.fixedPosition { positionAtFixedLocation() }
        }
    }
    @objc private func settingsClicked() {
        propertyPickers.forEach { $0.collapse() }
        openSettings?()
    }
    @objc private func clearInput() {
        guard state.canClearDraft else { return }
        if (window?.firstResponder as? NSTextView)?.hasMarkedText() == true { return }
        propertyPickers.forEach { $0.collapse() }
        window?.makeFirstResponder(titleEditor)
        do {
            try state.clearDraft()
            update()
            resetAfterSave()
        } catch { showError(error) }
    }
    @objc func saveClicked() { submit() }
    func submit() {
        guard bodyLoadError == nil else { return }
        if let editor = window?.firstResponder as? NSTextView, editor.hasMarkedText() { return }
        propertyPickers.forEach { $0.collapse() }
        scheduleForDraft { [self] in await state.submit { [weak self] in self?.orderOut() } }
    }
    @objc func resolvePending() {
        let alert = NSAlert(); alert.messageText = "Notionで保存結果を確認してください"
        alert.informativeText = "ページが作成済みなら「保存済み」を選んでください。見つからない場合だけ「再送を許可」を選ぶと、この下書きをもう一度保存できます。"
        let partialPage = state.draft.pendingPageID.flatMap(UUID.init(uuidString:))
        if partialPage != nil {
            alert.informativeText = "保存先にページが作成されています。本文が最後まで入っているか確認してください。新しく保存し直す場合は、Notion側の途中ページを先に整理してください。"
        }
        alert.addButton(withTitle: "キャンセル")
        alert.addButton(withTitle: "保存済み・下書きを閉じる")
        alert.addButton(withTitle: partialPage == nil ? "未保存を確認・再送を許可" : "途中ページを整理済み・再送を許可")
        if partialPage != nil { alert.addButton(withTitle: "Notionで確認") }
        let result = alert.runModal()
        if let partialPage, result.rawValue == NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1,
           let url = URL(string: "https://www.notion.so/" + partialPage.uuidString.replacingOccurrences(of: "-", with: "")) {
            NSWorkspace.shared.open(url)
            return
        }
        do {
            if result == .alertSecondButtonReturn { try state.resolvePending(discard: true) }
            if result == .alertThirdButtonReturn { try state.resolvePending(discard: false) }
        } catch { showError(error) }
    }
    func showError(_ error: Error) { let alert = NSAlert(error: error); alert.runModal() }
}
