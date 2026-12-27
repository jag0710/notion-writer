import AppKit
import NotionWriterCore

@MainActor
func verifyVideoAndPropertyRecall(root: URL) async throws {
    let location = root.appendingPathComponent("video-and-property-recall")
    OfflineProtocol.propertyRecallSchema = true
    OfflineProtocol.pageStatus = 200
    defer { OfflineProtocol.propertyRecallSchema = false }
    let state = try AppVerification.state(root: location)
    await state.sync()

    let shortLink = URL(string: "https://youtu.be/jNQXAC9IVRw?t=4")!
    for address in [
        shortLink.absoluteString,
        "https://www.youtube.com/watch?v=jNQXAC9IVRw&list=PL123",
        "https://youtube.com/shorts/jNQXAC9IVRw",
        "https://m.youtube.com/live/jNQXAC9IVRw",
        "https://www.youtube.com/embed/jNQXAC9IVRw"
    ] {
        let video = try YouTubeVideo(url: URL(string: address)!)
        try require(video.id == "jNQXAC9IVRw" && video.sourceURL.absoluteString == address,
                    "The YouTube video ID or original URL changed")
    }
    for address in [
        "https://www.youtube.com.evil.example/watch?v=jNQXAC9IVRw",
        "https://www.youtube.com/playlist?list=PL123",
        "https://www.youtube.com/watch?v=short"
    ] {
        try require((try? YouTubeVideo(url: URL(string: address)!)) == nil, "A non-video URL passed validation")
    }
    state.draft.title = "前のタイトル"
    state.draft.urls["url"] = "https://example.com/old"
    state.draft.body = "既存の本文"
    state.draft.tags = ["reference": ["character"], "notes": ["idea"]]
    let original = state.draft
    await state.addVideo(shortLink, loadTitle: { _ in throw URLError(.resourceUnavailable) }, canReplaceTitle: { true })
    try require(state.draft == original, "A failed video import altered the draft")
    await state.addVideo(shortLink, loadTitle: { _ in
        state.draft.title = "取得中に編集したタイトル"
        return "取得した動画タイトル"
    }, canReplaceTitle: { true })
    try require(state.draft.title == "取得中に編集したタイトル" && state.draft.urls == original.urls && state.draft.tags == original.tags,
                "An import overwrote a pending title edit")
    await state.addVideo(shortLink, loadTitle: { _ in "取得した動画タイトル" }, canReplaceTitle: { false })
    try require(state.draft.title == "取得中に編集したタイトル" && state.draft.urls == original.urls,
                "An import overwrote marked text")
    await state.addVideo(shortLink, loadTitle: { _ in "取得した動画タイトル" }, canReplaceTitle: { true })
    await state.addVideo(shortLink, loadTitle: { _ in "取得した動画タイトル" }, canReplaceTitle: { true })
    try require(state.draft.title == "取得した動画タイトル" && state.draft.urls["url"] == shortLink.absoluteString &&
                state.draft.tags == ["reference": ["character", "web"], "notes": ["idea"]] &&
                state.draft.body == original.body, "Video import did not update just the requested fields")
    let imported = state.draft
    try require(try AppVerification.state(root: location).draft == imported, "Video fields were not persisted")
    await state.submit()
    guard let payload = try OfflineProtocol.pagePayload.flatMap({ try JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
          let properties = payload["properties"] as? [String: [String: Any]] else {
        throw CheckFailure.failed("No page payload after sending imported video")
    }
    try require(properties["url"]?["url"] as? String == shortLink.absoluteString &&
                (properties["reference"]?["multi_select"] as? [[String: String]])?.compactMap { $0["id"] } == ["character", "web"],
                "Notion payload lost the URL or existing tag IDs")

    for index in 1...11 {
        state.draft.title = "送信 \(index)"
        state.draft.tags = ["reference": [index % 2 == 0 ? "web" : "character"], "notes": ["idea"]]
        state.draft.urls["url"] = "https://example.com/\(index)"
        await state.submit()
    }
    let reopened = try AppVerification.state(root: location)
    try require(reopened.recentSends.count == 5 && reopened.recentPropertyInputs.count == 3 &&
                reopened.recentPropertyInputs[0].tags["reference"] == ["character"] &&
                reopened.recentPropertyInputs[1].tags["reference"] == ["web"] &&
                reopened.recentPropertyInputs[2].tags["reference"] == ["character", "web"],
                "Recent property inputs did not persist in order independently of send history")
    var reversed = reopened.recentPropertyInputs[2]
    reversed.tags["reference"] = ["web", "character"]
    try require(RecentPropertyInput.unique([reversed] + reopened.recentPropertyInputs).count == 3,
                "Reversed tags or a repeated combination produced duplicates")
    let combinations = (0..<12).map { i -> RecentPropertyInput in
        var input = reversed
        input.tags = ["p": [String(i)]]
        return input
    }
    try require(RecentPropertyInput.unique(combinations) == Array(combinations.prefix(10)), "Recent cap failed")
    let cache = location.appendingPathComponent(RecentPropertyInput.filename + ".json")
    try require(try !String(contentsOf: cache, encoding: .utf8).contains("https"), "URL persisted in tag recall")
    let other = NotionDestination(name: "別の保存先", databaseID: UUID(), dataSourceID: UUID())
    try require(try AppVerification.state(root: location, destination: other).recentPropertyInputs.isEmpty,
                "Recent properties leaked across destinations")

    reopened.draft.title = "残すタイトル"
    reopened.draft.body = "残す本文"
    reopened.draft.tags = ["reference": ["web", "character"]]
    reopened.draft.urls = ["url": "https://example.com/draft"]
    let writer = WriterWindow(state: reopened)
    writer.propertiesButton.performClick(nil)
    guard let row = writer.properties.arrangedSubviews.first as? TagRow, row.propertyButton.title == "最近の項目" else {
        throw CheckFailure.failed("Recent items did not appear as the first property row")
    }
    try require(writer.properties.arrangedSubviews.filter { ($0 as? TagRow)?.propertyButton.title == "最近の項目" }.count == 1,
                "There should be one recent-items row in the main window")
    for tagRow in writer.tagRows {
        tagRow.filter()
        for index in 0..<tagRow.table.numberOfRows {
            try require(tagRow.tableView(tagRow.table, viewFor: tagRow.table.tableColumns.first, row: index) is TagCandidateButton,
                        "A tag picker included candidates from another source")
        }
    }
    writer.fitContent()
    writer.window?.contentView?.layoutSubtreeIfNeeded()
    let rowHeight = reopened.display.propertyRowHeight
    let heights = writer.properties.arrangedSubviews.map { $0.frame.height }
    try require(heights.allSatisfy { abs($0 - rowHeight) < 1.1 }, "Property row height mismatch \(heights) vs \(rowHeight)")
    print("PASS: compact row heights \(heights), window width \(writer.window?.frame.width ?? 0)")
    row.filter()
    try require(row.table.numberOfRows == 3 && row.table.selectedRow == 0,
                "The recent-items picker should show distinct saved inputs and select the newest")
    let selectedView = row.tableView(row.table, rowViewForRow: 0)
    selectedView?.isSelected = true
    let selectedButton = row.tableView(row.table, viewFor: row.table.tableColumns.first, row: 0) as? NSButton
    let title = selectedButton?.attributedTitle ?? NSAttributedString()
    let character = (title.string as NSString).range(of: "キャラクター")
    let idea = (title.string as NSString).range(of: "アイディア雑記")
    let address = (title.string as NSString).range(of: "https://example.com/11")
    try require(selectedView?.interiorBackgroundStyle == .normal &&
                character.location != NSNotFound && idea.location != NSNotFound && address.location == NSNotFound &&
                title.attribute(.backgroundColor, at: character.location, effectiveRange: nil) as? NSColor ==
                    NotionTagColors.named("blue").background &&
                title.attribute(.backgroundColor, at: idea.location, effectiveRange: nil) as? NSColor ==
                    NotionTagColors.named("yellow").background,
                "Recent items lost their tag palette or included a URL")
    let editor = NSTextView()
    try require(row.control(row.search, textView: editor, doCommandBy: #selector(NSResponder.moveUp(_:))) &&
                row.table.selectedRow == row.table.numberOfRows - 1, "Up did not wrap to the last candidate")
    try require(row.control(row.search, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))) &&
                row.table.selectedRow == 0, "Down did not wrap to the first selectable row")
    _ = row.control(row.search, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
    try require(reopened.draft.tags == ["reference": ["web", "character"], "notes": ["idea"]] &&
                reopened.draft.urls == ["url": "https://example.com/draft"] &&
                reopened.draft.title == "残すタイトル" && reopened.draft.body == "残す本文",
                "Enter did not merge tags without duplication")
    writer.focusProperty(0)
    guard let mode = row.recallMode else { throw CheckFailure.failed("Missing mode selector") }
    try require(mode.selectedSegment == 0 && mode.frame.height > 0 &&
                writer.tagRows.allSatisfy { $0.recallMode == nil }, "Wrong default or misplaced mode control")
    mode.selectedSegment = 1
    mode.sendAction(mode.action, to: mode.target)
    (row.tableView(row.table, viewFor: row.table.tableColumns.first, row: 1) as? NSButton)?.performClick(nil)
    try require(reopened.draft.tags["reference"] == ["web"] &&
                reopened.draft.urls["url"] == "https://example.com/draft", "Click did not restore the second property set")
    writer.focusProperty(0)
    try require(mode.selectedSegment == 0 && reopened.draft.title == "残すタイトル" &&
                reopened.draft.body == "残す本文", "Replace mode persisted or altered text")
    try verifyCandidateHover(row)
    _ = row.control(row.search, textView: editor, doCommandBy: #selector(NSResponder.insertTab(_:)))
    try require(writer.tagRows.first?.optionsPanel.isVisible == true && !row.optionsPanel.isVisible,
                "Tab moved to the wrong property after recent items")
    guard let tagIndex = writer.tagRows.firstIndex(where: { $0.table.numberOfRows > 1 }) else {
        throw CheckFailure.failed("Test schema is missing a multi-option tag picker")
    }
    writer.focusProperty(tagIndex + 1)
    let tags = writer.tagRows[tagIndex]
    try verifyCandidateHover(tags)
    tags.search.stringValue = "一致しない検索語 🎷"
    tags.filter()
    tags.table.layoutSubtreeIfNeeded()
    guard let emptyRow = tags.table.rowView(atRow: 0, makeIfNecessary: true) as? CandidateRow else {
        throw CheckFailure.failed("Search result placeholder row missing")
    }
    emptyRow.updateTrackingAreas()
    try require(!emptyRow.trackingAreas.contains(where: { $0.owner === emptyRow }) && !emptyRow.isHovered &&
                tags.table.selectedRow == -1, "The empty-results message acted like a selectable row")
    for direction in [#selector(NSResponder.moveLeft(_:)), #selector(NSResponder.moveRight(_:))] {
        writer.focusProperty(0)
        _ = row.control(row.search, textView: editor, doCommandBy: direction)
        try require(!row.optionsPanel.isVisible && writer.window?.firstResponder === writer.titleEditor,
                    "Horizontal arrows did not return title focus")
    }
    writer.window?.orderOut(nil)
    print("PASS: YouTube fields and failure safety, standalone recent items, hover, selected text contrast and Enter/click recall")
}


@MainActor
private func verifyCandidateHover(_ picker: TagRow) throws {
    picker.optionsPanel.contentView?.layoutSubtreeIfNeeded()
    let selectedRow = picker.table.selectedRow
    let chosenTags = picker.selection
    guard picker.table.numberOfRows > 1,
          let candidate = picker.table.rowView(atRow: 1, makeIfNecessary: true) as? CandidateRow,
          let window = candidate.window else { throw CheckFailure.failed("Second candidate row missing") }
    candidate.updateTrackingAreas()
    guard let tracking = candidate.trackingAreas.first(where: { $0.owner === candidate }),
          tracking.options.contains([.inVisibleRect, .mouseMoved]), window.acceptsMouseMovedEvents else {
        throw CheckFailure.failed("Candidate did not track the visible row")
    }
    let point = candidate.convert(NSPoint(x: candidate.bounds.midX, y: candidate.bounds.midY), to: nil)
    func pointerEvent(_ type: NSEvent.EventType) throws -> NSEvent {
        guard let event = NSEvent.enterExitEvent(with: type, location: point, modifierFlags: [],
                                                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                eventNumber: 0, trackingNumber: 0, userData: nil) else {
            throw CheckFailure.failed("Could not construct candidate pointer event")
        }
        return event
    }

    try require(!candidate.isHovered, "Opening the picker highlighted an idle candidate")
    candidate.mouseEntered(with: try pointerEvent(.mouseEntered))
    try require(!candidate.isHovered, "A row appearing under a stationary pointer was highlighted")
    guard let motion = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                                          timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                          eventNumber: 0, clickCount: 0, pressure: 0) else {
        throw CheckFailure.failed("Could not construct candidate mouse movement")
    }
    candidate.mouseMoved(with: motion)
    try require(candidate.isHovered && picker.table.selectedRow == selectedRow && picker.selection == chosenTags,
                "Pointer movement did not highlight the candidate independently of keyboard focus and chosen tags")
    candidate.mouseExited(with: try pointerEvent(.mouseExited))
    try require(!candidate.isHovered, "Candidate stayed highlighted after the cursor left")
}

@MainActor
func verifyFixedPropertyList(root: URL) throws {
    let state = try AppVerification.state(root: root.appendingPathComponent("fixed-properties"))
    let options = (0..<42).map { TagOption(id: "t\($0)", name: "候補 \($0)") }
    func schema(_ count: Int) -> Schema {
        let tags = (0..<count).map {
            WriterProperty(id: "p\($0)", name: "分類 \($0)", type: "multi_select", options: options)
        }
        return Schema(databaseID: "demo", dataSourceID: "demo", databaseName: "検証",
                      properties: tags + [WriterProperty(id: "url", name: "URL", type: "url")])
    }
    state.schema = schema(9)
    state.display = DisplayPreferences()
    state.draft.title = String(repeating: "長い入力の折り返しと行間を確認します。\n", count: 100)
    state.draft.tags = ["p8": ["t3"]]
    state.draft.body = String(repeating: "本文の段落\n", count: 150)
    let draft = state.draft
    let writer = WriterWindow(state: state)
    let panel = writer.window!
    panel.makeKeyAndOrderFront(nil)
    defer { panel.orderOut(nil) }
    writer.propertiesButton.performClick(nil)
    func verifyVisibleRows() throws {
        writer.fitContent()
        panel.contentView?.layoutSubtreeIfNeeded()
        let rows = writer.properties.arrangedSubviews.filter { !$0.isHidden }
        try require(writer.properties.enclosingScrollView == nil && !rows.isEmpty, "List can scroll or has no rows")
        try require(rows.allSatisfy { $0.visibleRect.height >= $0.frame.height - 1 &&
                    abs($0.frame.height - 24 * state.display.scale) < 1.1 }, "Clipped or crowded properties")
        try require(writer.rootStack.frame.minY >= writer.tabBar.frame.maxY - 1,
                    "Controls overlap the tab strip")
        if let screen = panel.screen {
            try require(panel.frame.maxY <= screen.frame.maxY - 109.5 &&
                        panel.frame.minY >= screen.frame.minY + 109.5, "Property list exceeded vertical margins")
        }
        if (panel.screen?.visibleFrame.height ?? 0) > 900 && state.visibleSchema.tags.count == 9 {
            try require(rows.count == 11 && writer.propertyPages.isHidden, "Ordinary list should fit on one page")
        }
    }
    try verifyVisibleRows()
    let initialFrame = writer.properties.convert(writer.properties.bounds, to: nil)
    writer.titleEditor.scrollRangeToVisible(NSRange(location: 0, length: 0))
    writer.titleEditor.scrollRangeToVisible(NSRange(location: draft.title.utf16.count, length: 0))
    try require(initialFrame == writer.properties.convert(writer.properties.bounds, to: nil),
                "Title scrolling moved properties")
    writer.toggleBody()
    try verifyVisibleRows()
    writer.focusProperty(9)
    let picker = writer.tagRows[8]
    try require(picker.optionsPanel.isVisible && picker.table.numberOfRows == 42 &&
                picker.scroll.hasVerticalScroller, "Inner tag picker lost scrolling")
    picker.collapse()
    state.schema = schema(60)
    writer.update()
    try verifyVisibleRows()
    try require(!writer.propertyPages.isHidden && writer.propertyPages.numberOfItems > 1, "Missing overflow menu")
    writer.propertyPages.selectItem(at: writer.propertyPages.numberOfItems - 1)
    writer.propertyPages.sendAction(writer.propertyPages.action, to: writer.propertyPages.target)
    try verifyVisibleRows()
    try require(writer.urlFields[0].window == panel && !writer.urlFields[0].isHiddenOrHasHiddenAncestor,
                "Final URL field unreachable")
    writer.focusProperty(0)
    try require(writer.propertyPages.indexOfSelectedItem == 0 && state.draft == draft,
                "Keyboard navigation lost the first page or changed draft")
    (writer.properties.arrangedSubviews.first as? TagRow)?.collapse()
    print("PASS: fixed properties, 11-row long draft, body, tabs, scrolling picker and 62-row pagination")
}

@MainActor
func verifyPropertyDisclosure(root: URL) throws {
    let location = root.appendingPathComponent("property-disclosure")
    let state = try AppVerification.state(root: location)
    state.schema = .demo
    state.schema?.properties.append(.init(id: "url", name: "URL", type: "url"))
    state.draft.title = "入力中のメモ"
    state.draft.tags = ["tags": ["idea"]]
    state.draft.urls = ["url": "https://example.org/test"]
    state.draft.body = "下書きの本文"
    let draft = state.draft
    let writer = WriterWindow(state: state)
    state.updated = { [weak writer] in writer?.update() }
    guard let panel = writer.window, let recent = writer.properties.arrangedSubviews.first as? TagRow else {
        throw CheckFailure.failed("Missing property UI")
    }
    panel.makeKeyAndOrderFront(nil)
    defer { panel.orderOut(nil) }
    func key(_ window: NSWindow, back: Bool = false, escape: Bool = false) throws {
        let character = escape ? "\u{1b}" : (back ? "\u{19}" : "\t")
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: back ? .shift : [],
                                           timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                           characters: character, charactersIgnoringModifiers: character,
                                           isARepeat: false, keyCode: escape ? 53 : 48) else {
            throw CheckFailure.failed("Could not create property navigation event")
        }
        window.sendEvent(event)
    }
    func collapsed() -> Bool {
        !state.propertiesExpanded && writer.propertiesButton.title == "プロパティを表示" &&
        (recent.window == nil || recent.isHiddenOrHasHiddenAncestor) && !recent.optionsPanel.isVisible
    }
    panel.makeFirstResponder(writer.titleEditor)
    panel.contentView?.layoutSubtreeIfNeeded()
    let caret = NSRange(location: 2, length: 0)
    writer.titleEditor.setSelectedRange(caret)
    let shortHeight = panel.frame.height
    try require(collapsed() && writer.propertiesButton.convert(writer.propertiesButton.bounds, to: nil).minY >
                writer.bodyButton.convert(writer.bodyButton.bounds, to: nil).maxY, "Initial disclosure layout")
    writer.propertiesButton.performClick(nil)
    try require(state.propertiesExpanded && writer.propertiesButton.title == "プロパティを隠す" &&
                recent.window == panel && !recent.isHiddenOrHasHiddenAncestor && panel.frame.height > shortHeight + 50,
                "Click did not expose the rows")
    writer.propertiesButton.performClick(nil)
    try require(collapsed() && abs(panel.frame.height - shortHeight) < 1, "Closed list left a gap")
    try key(panel)
    try require(recent.optionsPanel.isVisible && state.propertiesExpanded, "Tab did not open recent items")
    try key(recent.optionsPanel, back: true)
    try require(collapsed() && panel.firstResponder === writer.titleEditor && writer.titleEditor.selectedRange() == caret,
                "Shift-Tab did not return to title and caret")
    writer.toggleBody()
    panel.makeFirstResponder(writer.titleEditor)
    try key(panel, back: true)
    try require(state.propertiesExpanded && writer.urlFields.first?.currentEditor() != nil, "Reverse Tab skipped URL")
    try key(panel)
    try require(collapsed() && panel.firstResponder === writer.titleEditor && !writer.bodyScroll.isHidden,
                "Tab after URL failed with body expanded")
    try key(panel)
    try key(recent.optionsPanel, escape: true)
    try require(collapsed() && panel.isVisible && panel.firstResponder === writer.titleEditor,
                "Escape in recent picker did not collapse")
    writer.propertiesButton.performClick(nil)
    try key(panel, escape: true)
    try require(collapsed() && panel.isVisible && state.draft == draft, "Escape changed the draft or hid the window")
    writer.propertiesButton.performClick(nil)
    let first = state.selectedTabID
    writer.newTab()
    try require(collapsed(), "New tab inherited disclosure state")
    try state.moveTab(from: 1, to: 0)
    writer.switchTab(1)
    try require(state.selectedTabID == first && state.propertiesExpanded && recent.window == panel,
                "Disclosure did not follow its tab")
    try state.flush()
    let restored = try AppVerification.state(root: location)
    try require(restored.propertiesExpanded && restored.draft == draft, "Restart lost state or input")
    try restored.selectTab(0)
    try require(!restored.propertiesExpanded, "State leaked into another tab")
    print("PASS: property disclosure, keyboard loop, Escape, draft integrity, tab reorder and restart")
}
