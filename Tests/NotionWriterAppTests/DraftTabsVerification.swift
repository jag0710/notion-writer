import AppKit
import NotionWriterCore

extension AppVerification {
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
        try require(!writer.tabBar.isHidden && writer.tabBar.frame.height == 30 && writer.tabBar.close.isHidden,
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
