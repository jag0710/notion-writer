import AppKit
import NotionWriterCore

extension AppVerification {
    @MainActor static func verifyTabWindowPosition(root: URL) throws {
        let domain = "NotionWriterPosition." + UUID().uuidString
        let prefs = UserDefaults(suiteName: domain)!
        defer { prefs.removePersistentDomain(forName: domain) }
        let state = try Self.state(root: root.appendingPathComponent("tab-position"), preferences: prefs)
        let writer = WriterWindow(state: state)
        state.updated = { [weak writer] in writer?.update() }
        let panel = writer.window!
        panel.makeKeyAndOrderFront(nil)
        defer { panel.orderOut(nil) }
        let visible = panel.screen!.visibleFrame
        func checkPosition(_ action: String) throws {
            let frame = panel.frame
            let target = visible.midY + visible.height * 0.08
            let center = min(target, visible.maxY - 20 - frame.height / 2)
            try require(abs(frame.midY - center) <= 1 && abs(frame.midX - visible.midX) <= 1,
                        "Tab position after \(action): got \(frame.midY), expected \(center)")
        }

        writer.titleEditor.insertText(String(repeating: "長いメモです。\n", count: 180),
                                      replacementRange: NSRange(location: 0, length: 0))
        try require(abs(panel.frame.height - (visible.height - 40)) <= 2, "Long tab should fill available height")
        writer.newTab() // Also reveals the hidden tab bar.
        try checkPosition("new tab")
        writer.switchTab(0)
        try checkPosition("long tab")
        writer.switchTab(1)
        try checkPosition("empty tab")
        let top = panel.frame.maxY
        writer.titleEditor.insertText("短いメモ\n二行目\n三行目", replacementRange: NSRange(location: 0, length: 0))
        try require(abs(panel.frame.maxY - top) <= 1, "Typing moved the top edge")
        writer.switchTab(0)
        writer.closeTab()
        try checkPosition("close long tab")

        var display = state.display
        display.fixedPosition = false
        state.setDisplay(display)
        panel.setFrameTopLeftPoint(NSPoint(x: panel.frame.minX, y: visible.maxY - 55))
        let freeTop = panel.frame.maxY
        writer.newTab()
        try require(abs(panel.frame.maxY - freeTop) <= 1, "Free placement changed on tab creation")
        writer.switchTab(0)
        try require(abs(panel.frame.maxY - freeTop) <= 1, "Free placement changed on tab switch")
        print("PASS: tab window position, long/empty/short tabs, new, close, typing and free placement")
    }

    @MainActor static func verifyTabs(root: URL) async throws {
        let location = root.appendingPathComponent("tabs")
        let target = TestDestination.target
        let store = try LocalStore(root: location)
        var old = Draft()
        old.title = "以前の下書き"
        old.body = "最初の本文\n\n空行"
        old.urls["url"] = "https://example.org/keep"
        old.tags["tags"] = ["idea"]
        try store.write(old, name: store.draftName(for: target.connection))
        let state = try Self.state(root: location)
        let writer = WriterWindow(state: state)
        state.updated = { [weak writer] in writer?.update() }
        let panel = writer.window!
        panel.makeKeyAndOrderFront(nil)
        defer { panel.orderOut(nil) }
        try require(writer.tabBar.isHidden && state.draft == old && state.tabs.count == 1, "Legacy draft migration")
        var settingsOpened = false
        writer.openSettings = { settingsOpened = true }
        writer.settingsButton.performClick(nil)
        try require(settingsOpened, "Gear did not call settings")
        writer.tabsButton.performClick(nil)
        panel.contentView?.layoutSubtreeIfNeeded()
        try require(!writer.tabBar.isHidden && abs(writer.tabBar.frame.height - 25 * state.display.scale) < 1 && writer.tabBar.close.isHidden,
                    "Tab controls missing or oversized")
        writer.toggleBody()
        writer.tabBar.add.performClick(nil)
        try require(state.tabs.count == 2 && state.draft.isEmpty && writer.titleEditor.string.isEmpty &&
                    writer.bodyScroll.isHidden && writer.bodyEditor.string.isEmpty, "New tab carried over input")
        writer.titleEditor.insertText("二番目", replacementRange: NSRange(location: 0, length: 0))
        writer.toggleBody()
        let note = String(repeating: "クリアしても戻せる文章🎷\n", count: 120)
        writer.bodyEditor.insertText(note, replacementRange: NSRange(location: 0, length: 0))
        let second = state.draft
        try require(second.body == note && second.title == "二番目", "Editing second tab failed")
        panel.contentView?.layoutSubtreeIfNeeded()
        func drag(_ source: Int, _ destination: Int, cancel: Bool = false) throws {
            let buttons = writer.tabBar.buttons
            func event(_ type: NSEvent.EventType, _ index: Int) throws -> NSEvent {
                let button = buttons[index]
                let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                                     windowNumber: panel.windowNumber, context: nil,
                                                     eventNumber: 0, clickCount: 1, pressure: 1) else {
                    throw CheckFailure.failed("Missing drag event")
                }
                return event
            }
            let down = try event(.leftMouseDown, source)
            let dragged = try event(.leftMouseDragged, destination)
            let up = try event(.leftMouseUp, destination)
            let ids = state.tabs.map(\.id)
            panel.sendEvent(down)
            panel.sendEvent(dragged)
            try require(state.tabs.map(\.id) == ids, "Drag committed before mouse-up")
            if cancel {
                let outside = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 100, y: 200),
                                                 modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
                panel.sendEvent(outside)
            } else { panel.sendEvent(up) }
        }
        let active = state.selectedTabID
        try drag(0, 1, cancel: true)
        try require(state.tabs.map(\.draft) == [old, second], "Outside drop changed order")
        try drag(0, 1)
        let reordered = try Self.state(root: location)
        try require(reordered.tabs.map(\.draft) == [second, old] && reordered.selectedTabID == active &&
                    state.selectedIndex == 0 && writer.bodyEditor.string == note && writer.titleEditor.editHistory.canUndo,
                    "Inactive tab drag changed selection, contents, undo or persisted order")
        try drag(0, 1)
        try require(state.tabs.map(\.draft) == [old, second] && state.selectedTabID == active &&
                    state.selectedIndex == 1, "Moving the selected tab lost its identity")
        try drag(1, 0)
        try require(state.tabs.map(\.draft) == [second, old] && state.selectedIndex == 0, "Left drag failed")
        try state.moveTab(from: 0, to: 1)
        try state.moveTab(from: 1, to: 2)
        try require(state.selectedTabID == active && state.selectedIndex == 1, "Invalid move changed selection")
        print("PASS: mouse drag of active and inactive tabs, cancellation, undo and persisted order")
        writer.tabBar.buttons[0].performClick(nil)
        try require(state.draft == old && writer.titleEditor.string == old.title && !writer.bodyScroll.isHidden &&
                    writer.bodyEditor.string.contains("最初の本文") && !writer.titleEditor.editHistory.canUndo,
                    "A tab switch leaked editor contents or undo")
        writer.tabsButton.performClick(nil)
        let reopened = try Self.state(root: location)
        try require(reopened.selectedIndex == 0 && reopened.tabs.map(\.draft) == [old, second], "Restart lost a tab or selection")
        try state.selectTab(1)
        try state.clearDraft()
        let record = state.recentSends[0]
        try require(record.result == .cleared && record.draft == second && state.draft.isEmpty &&
                    !state.canRetry(record) && state.tabs.first?.draft == old, "Unsafe clear")
        let requests = OfflineProtocol.pageRequests
        await state.retry(record.id, confirmedMissing: true)
        try require(OfflineProtocol.pageRequests == requests && state.recentPropertyInputs.isEmpty, "Clear treated as send")
        state.draft.title = "作業中"
        try state.restore(record.id)
        try require(state.draft == second && state.tabs[1].draft.title == "作業中", "Restore overwrote other work")
        writer.toggleTabs()
        writer.tabBar.close.performClick(nil)
        try require(state.tabs.count == 2 && state.recentSends.first?.result == .closed &&
                    state.recentSends.first?.draft == second && state.draft.title == "作業中", "Close failed to archive")
        state.draft.submissionPending = true
        try state.closeTab(1)
        try require(state.tabs.count == 2 && state.draft.submissionPending, "Pending draft was closed")
        state.draft.submissionPending = false
        state.importingImages = true
        try state.moveTab(from: 1, to: 0)
        try state.selectTab(0)
        try state.newTab()
        try require(state.selectedIndex == 1 && state.tabs.count == 2, "Switched during import")
        state.importingImages = false
        OfflineProtocol.pageStatus = 200
        await state.submit()
        try require(state.draft.isEmpty && state.tabs[0].draft == old && state.recentSends.first?.result == .sent,
                    "Successful send affected another tab")
        state.draft.title = "予約時の入力"
        let beforeSwitch = OfflineProtocol.pageRequests
        writer.submit()
        try state.selectTab(0)
        try await Task.sleep(for: .milliseconds(60))
        try require(state.draft == old && OfflineProtocol.pageRequests == beforeSwitch,
                    "A queued send submitted a different tab")
        let other = NotionDestination(name: "別の保存先", databaseID: UUID(), dataSourceID: UUID())
        let alternative = try Self.state(root: location, destination: other)
        try alternative.restore(record.id)
        try require(alternative.tabs.count == 1 && alternative.draft.isEmpty, "Restored into different destination")
        let many = try Self.state(root: root.appendingPathComponent("many-tabs"))
        for index in 0..<6 {
            if index > 0 { try many.newTab() }
            many.draft.title = String(index)
        }
        try many.selectTab(3)
        try many.moveTab(from: 0, to: 5)
        try many.moveTab(from: 4, to: 1)
        try require(many.tabs.map(\.draft.title) == ["1", "5", "2", "3", "4", "0"] &&
                    many.selectedIndex == 3 && many.draft.title == "3", "Crossing several tabs lost focus")
        let preview = try AppState(qa: true, dataRoot: root.appendingPathComponent("local-clear"))
        preview.draft = old
        try preview.clearDraft()
        try preview.restore(preview.recentSends[0].id)
        try require(preview.draft == old, "Unconnected draft lost")
        let failed = try Self.state(root: root.appendingPathComponent("disk-failure"))
        failed.draft = second
        try FileManager.default.createDirectory(at: failed.store.root.appendingPathComponent("send-history.json"),
                                                withIntermediateDirectories: true)
        do { try failed.clearDraft() } catch {}
        try require(failed.draft == second, "History failure discarded current draft")
        let file = UUID().uuidString + ".png"
        let image = DraftImage(name: "test", localFile: file, contentType: "image/png", byteCount: 4)
        preview.draft.images = [image]
        let imageURL = try ImageAttachments.url(for: image, root: preview.store.root)
        try Data("test".utf8).write(to: imageURL)
        try preview.newTab()
        var orphaned = false
        try ImageAttachments.tidyCache(root: preview.store.root, now: Date.distantFuture) { _ in orphaned = true }
        try require(!orphaned, "Inactive tab image marked for trash")
        try preview.selectTab(1)
        try preview.clearDraft()
        try ImageAttachments.tidyCache(root: preview.store.root, now: Date.distantFuture) { _ in orphaned = true }
        try require(!orphaned, "Cleared image marked for trash")
        print("PASS: tab bar, settings, migration, isolation, restart, clear, close, restore, disk failure and image retention")
    }
}
