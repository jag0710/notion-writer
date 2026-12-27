import AppKit

extension AppVerification {
    @MainActor static func verifyEditorUndo(root: URL) async throws {
        let location = root.appendingPathComponent("editor-undo")
        let state = try state(root: location)
        let writer = WriterWindow(state: state)
        guard let panel = writer.window as? WriterPanel else { throw CheckFailure.failed("Writer panel missing") }
        panel.makeKeyAndOrderFront(nil)
        defer { panel.orderOut(nil) }

        func shortcut(redo: Bool = false) throws {
            let modifiers: NSEvent.ModifierFlags = redo ? [.command, .shift] : .command
            let key = redo ? "Z" : "z"
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                              timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                              characters: key, charactersIgnoringModifiers: key,
                                              isARepeat: false, keyCode: 6) else {
                throw CheckFailure.failed("Unable to construct the history shortcut")
            }
            try require(panel.performKeyEquivalent(with: event), "Writer did not handle the history shortcut")
        }

        try require(panel.makeFirstResponder(writer.titleEditor), "Could not focus the title")
        writer.titleEditor.insertText("日本語🎷", replacementRange: NSRange(location: NSNotFound, length: 0))
        try require(state.draft.title == "日本語🎷", "Title editing did not reach the draft")
        await Task.yield()
        try shortcut()
        try require(writer.titleEditor.string.isEmpty && state.draft.title.isEmpty, "Title undo did not reach the draft")
        try shortcut(redo: true)
        try require(writer.titleEditor.string == "日本語🎷" && state.draft.title == "日本語🎷",
                    "Title redo did not reach the draft")

        writer.toggleBody()
        let body = writer.bodyEditor
        try require(panel.firstResponder === body, "Could not focus the body")
        try shortcut()
        try require(state.draft.title == "日本語🎷" && state.draft.body.isEmpty, "Body undo affected the title")

        body.insertText("本文", replacementRange: NSRange(location: NSNotFound, length: 0))
        await Task.yield()
        try shortcut()
        try require(body.string.isEmpty && state.draft.body.isEmpty, "Body typing was not undone")
        try shortcut(redo: true)
        try require(body.string == "本文" && state.draft.body == "本文", "Body typing was not recovered")
        body.breakUndoCoalescing()
        body.applyColor("gray_background", replacing: NSRange(location: body.string.utf16.count, length: 0))
        await Task.yield()
        let styled = state.draft.formattedBody
        try require(body.textStorage?.attribute(.bodyColor, at: 0, effectiveRange: nil) as? String == "gray_background",
                    "Body formatting did not apply")
        try shortcut()
        try require(body.string == "本文" && body.textStorage?.attribute(.bodyColor, at: 0, effectiveRange: nil) == nil &&
                    state.draft.formattedBody != styled, "Undo did not restore the old body formatting")
        try shortcut(redo: true)
        try require(body.string == "本文" && state.draft.formattedBody == styled, "Redo did not restore the formatted draft")
        try state.flush()
        let reloaded = try Self.state(root: location)
        try require(reloaded.draft == state.draft, "Undo and redo produced a draft that could not be reopened")

        try require(panel.makeFirstResponder(writer.titleEditor), "Could not return to the title")
        let title = writer.titleEditor
        title.setMarkedText("へんかん", selectedRange: NSRange(location: 4, length: 0),
                            replacementRange: NSRange(location: NSNotFound, length: 0))
        let composing = title.string
        try shortcut()
        try require(title.hasMarkedText() && title.string == composing, "Undo interrupted Japanese IME composition")
        title.unmarkText()

        try state.clearDraft()
        writer.update()
        try require(title.undoManager?.canUndo == false && body.undoManager?.canUndo == false &&
                    title.undoManager?.canRedo == false && body.undoManager?.canRedo == false,
                    "Clearing the draft left an editor's undo or redo history")
        print("PASS: title and body shortcuts, separate history, formatting, IME protection and draft persistence")
    }

    @MainActor static func verifyTitleLineSpacing(root: URL) throws {
        let domain = "NotionWriterLineSpacing." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let initial = DisplayPreferences.load(from: defaults)
        try require(initial.titleSize == 18 && initial.overallPercent == 115 && initial.bodySize == 15 &&
                    initial.propertySize == 12 && initial.propertyRowHeight == 21 * initial.scale &&
                    initial.writerWidth(available: 2000) == 1078 * initial.scale &&
                    initial.writerWidth(available: 1280) == 1232, "Incorrect defaults or screen limit")
        var customized = initial
        customized.overallPercent = 105
        customized.propertySize = 14
        customized.save(to: defaults)
        try require(DisplayPreferences.load(from: defaults) == customized, "Customized settings overwritten")
        defaults.set(Data(#"{"titleSize":22,"sizeBaselineVersion":2}"#.utf8), forKey: "displayPreferences")
        let location = root.appendingPathComponent("title-line-spacing")
        let state = try Self.state(root: location, preferences: defaults)
        try require(state.display.titleLineSpacing == 4 && state.display.titleSize == 22,
                    "An older preference lacked the new default or lost its title font size")
        state.draft.title = "一行目\n二行目"
        let writer = WriterWindow(state: state)
        let settings = SettingsWindow(state: state)
        state.updated = { [weak writer, weak settings] in
            writer?.update()
            settings?.update()
        }
        guard let slider = settings.sizeSliders["titleLineSpacing"], let layout = writer.titleEditor.layoutManager,
              let container = writer.titleEditor.textContainer else {
            throw CheckFailure.failed("Missing title line spacing slider or editor layout")
        }

        func linePositions() -> [CGFloat] {
            layout.ensureLayout(for: container)
            var positions: [CGFloat] = []
            layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { rect, _, _, _, _ in
                positions.append(rect.minY)
            }
            return positions
        }
        func changeSpacing(_ spacing: Double) {
            slider.doubleValue = spacing
            if let action = slider.action { NSApp.sendAction(action, to: slider.target, from: slider) }
        }

        changeSpacing(0)
        let compactLines = linePositions()
        let compactHeight = writer.titleHeight.constant
        let caret = NSRange(location: 2, length: 0)
        writer.titleEditor.setSelectedRange(caret)
        changeSpacing(12)
        let looseLines = linePositions()
        let preview = settings.preview.attributedStringValue
        let style = preview.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        try require(compactLines.count == 2 && looseLines.count == 2 && looseLines[1] > compactLines[1] + 10 &&
                    writer.titleHeight.constant > compactHeight + 10 && writer.titleEditor.selectedRange() == caret &&
                    writer.titleEditor.string == state.draft.title && preview.string.contains("\n") &&
                    style?.lineSpacing == state.display.scaledTitleLineSpacing,
                    "Manual line breaks, editor height, selection or preview did not follow spacing")

        state.draft.title = String(repeating: "日本語のタイトルを折り返して表示", count: 5)
        writer.update()
        changeSpacing(0)
        let compactWrap = linePositions()
        changeSpacing(12)
        let looseWrap = linePositions()
        try require(compactWrap.count > 1 && looseWrap.count == compactWrap.count &&
                    looseWrap[1] > compactWrap[1] + 10,
                    "Wrapped title lines did not follow spacing")
        try require(try Self.state(root: location, preferences: defaults).display.titleLineSpacing == 12,
                    "Line spacing did not survive reloading settings")
        let title = writer.titleEditor
        writer.window?.makeFirstResponder(title)
        title.setMarkedText("にほんご", selectedRange: NSRange(location: 5, length: 0),
                            replacementRange: NSRange(location: NSNotFound, length: 0))
        let composing = title.string
        changeSpacing(8)
        try require(title.hasMarkedText() && title.string == composing,
                    "Changing title spacing interrupted Japanese input composition")
        title.unmarkText()
        settings.resetDisplay()
        try require(state.display == initial &&
                    slider.doubleValue == DisplayPreferences.defaultTitleLineSpacing,
                    "Reset did not restore standard title spacing")
        print("PASS: title line spacing slider, manual and wrapped lines, preview, saved settings and reset")
    }

}
