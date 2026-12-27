import AppKit
import NotionWriterCore

@MainActor final class AppState {
    private static let historyLimitKey = "sendHistoryLimit"

    let store: LocalStore
    private let preferences: UserDefaults
    private(set) var historyLimit: Int
    private(set) var activeDestination: NotionDestination?
    var connection: Connection? { activeDestination?.connection }
    var schema: Schema?
    private var workspace: DraftTabs
    var tabs: [DraftTabs.Tab] { workspace.tabs }
    var occupiedCount: Int { tabs.filter { !$0.draft.isEmpty }.count }
    var vacantCount: Int { workspace.vacant.count }
    var overflowCount: Int { workspace.overflow.count }
    var canClearAll: Bool {
        canChangeTabs && occupiedCount > 0 && !tabs.contains { $0.draft.submissionPending }
    }
    var selectedIndex: Int { workspace.selection }
    var selectedTabID: UUID { tabs[selectedIndex].id }
    var propertiesExpanded: Bool {
        get { workspace.tabs[selectedIndex].propertiesExpanded ?? false }
        set {
            guard newValue != propertiesExpanded else { return }
            workspace.tabs[selectedIndex].propertiesExpanded = newValue ? true : nil
            scheduleDraftSave()
        }
    }
    var canChangeTabs: Bool { !busy && !importingImages && !changingDestination }
    var draft: Draft {
        get { workspace.current }
        set { workspace.current = newValue }
    }
    var status = "未接続 · サンプルタグを表示中 · 下書きはローカル保存"
    var busy = false
    var syncing = false
    private(set) var changingDestination = false
    private(set) var draftRevision = 0
    var importingImages = false
    var updated: (() -> Void)?
    var submissionStarted: (() -> Void)?
    var saved: (() -> Void)?
    var submissionFailed: (() -> Void)?
    private(set) var recentSends: [SendRecord]
    private var recentPropertiesByDestination: [String: [RecentPropertyInput]]

    var recentPropertyInputs: [RecentPropertyInput] {
        guard let connection else { return [] }
        let key = store.draftName(for: connection)
        let inputs = recentPropertiesByDestination[key] ?? recentSends
            .filter { !$0.isLocalCopy && $0.destination?.connection == connection }
            .map { RecentPropertyInput(draft: $0.draft) }
        let schema = visibleSchema
        return RecentPropertyInput.unique(inputs.map { $0.available(in: schema) })
    }
    private(set) var sendingID: UUID?
    private(set) var historyFeedback: String?
    private var pendingSave: DispatchWorkItem?
    private var generation = 0
    private let clientOverride: (() throws -> NotionClient)?
    private var retryNotBefore = Date.distantPast
    var display: DisplayPreferences
    private(set) var clearShortcut = Shortcut.loadClear()
    var canClearDraft: Bool {
        !busy && !importingImages && !changingDestination && !draft.submissionPending && !draft.isEmpty
    }
    let qa: Bool
    var visibleSchema: Schema { schema ?? .demo }
    var sourceURLProperty: WriterProperty? {
        let properties = visibleSchema.urls
        return properties.first { $0.name.caseInsensitiveCompare("URL") == .orderedSame }
            ?? (properties.count == 1 ? properties.first : nil)
    }
    init(qa: Bool, dataRoot: URL? = nil, exclusiveStore: Bool = false, clientOverride: (() throws -> NotionClient)? = nil,
         preferences: UserDefaults = .standard) throws {
        self.clientOverride = clientOverride
        self.qa = qa
        self.preferences = preferences
        display = DisplayPreferences.load(from: preferences)
        let savedLimit = preferences.integer(forKey: Self.historyLimitKey)
        historyLimit = SendRecord.limits.contains(savedLimit) ? savedLimit : SendRecord.defaultLimit
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Notion Writer"
        let base = if let dataRoot {
            dataRoot
        } else {
            try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                        appropriateFor: nil, create: true)
                .appendingPathComponent(qa ? name + " Preview" : name, isDirectory: true)
        }
        let local = try LocalStore(root: base, exclusive: exclusiveStore)
        let destination = qa ? nil : try local.read(NotionDestination.self, name: "destination")
        try destination?.validateIDs()
        let storedConnection = destination?.connection
        store = local
        activeDestination = destination
        schema = try local.read(Schema.self, name: cacheName(storedConnection))
        workspace = try local.read(DraftTabs.self, name: local.draftName(for: storedConnection)) ?? DraftTabs()
        recentSends = Array(try SendRecord.load(from: local, destination: destination).prefix(historyLimit))
        recentPropertiesByDestination = (try? local.read([String: [RecentPropertyInput]].self,
                                                         name: RecentPropertyInput.filename)) ?? [:]
        if draft.submissionPending { status = pendingSaveMessage }
        else if let target = activeDestination { status = target.name + " · キャッシュを表示中" }
    }
    func setHistoryLimit(_ limit: Int) throws {
        guard !busy, SendRecord.limits.contains(limit), limit != historyLimit else { return }
        if recentSends.count > limit {
            let retained = Array(recentSends.prefix(limit))
            try store.write(retained, name: SendRecord.filename)
            recentSends = retained
        }
        historyLimit = limit
        preferences.set(limit, forKey: Self.historyLimitKey)
        updated?()
    }

    func setDisplay(_ value: DisplayPreferences) {
        display = value.normalized(); display.save(to: preferences); updated?()
    }
    func edited() {
        if !draft.submissionPending { draft.submissionID = nil }
        scheduleDraftSave()
    }
    private func scheduleDraftSave() {
        pendingSave?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                do { try self.flush() } catch { self.status = "下書き保存に失敗: " + error.localizedDescription; self.updated?() }
            }
        }
        pendingSave = item; DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }
    func flush() throws {
        pendingSave?.cancel(); pendingSave = nil
        try store.write(workspace, name: store.draftName(for: connection))
    }
    func setClearShortcut(_ value: Shortcut) {
        clearShortcut = value
        value.saveClear()
    }
    func clearDraft() throws {
        guard canClearDraft else { return }
        try archive(draft, as: .cleared)
        try writeEditor(Draft())
        draftRevision += 1
        status = "入力をクリアしました。設定の「履歴」から復元できます。"
        updated?()
    }

    private func archive(_ value: Draft, as result: SendRecord.Result) throws {
        guard !value.isEmpty else { return }
        try saveRecord(SendRecord(id: UUID(), destination: activeDestination, attemptedAt: Date(),
                                  draft: value, result: result))
        historyFeedback = nil
    }

    private func commitTabs(_ next: DraftTabs) throws {
        let changed = next.tabs[next.selection].id != selectedTabID
        try persist(next)
        if changed {
            draftRevision += 1
            status = draft.submissionPending ? pendingSaveMessage : ""
        }
        updated?()
    }

    func selectEmptyTab() throws {
        guard canChangeTabs else { return }
        guard let index = workspace.vacant.first else { NSSound.beep(); return }
        try selectTab(index)
    }

    func restoreOverflow() throws {
        guard canChangeTabs, let index = workspace.vacant.first, !workspace.overflow.isEmpty else { return }
        var next = workspace
        next.tabs[index] = next.overflow.removeFirst()
        next.selection = index
        try commitTabs(next)
    }

    func selectTab(_ index: Int) throws {
        guard canChangeTabs, tabs.indices.contains(index), index != selectedIndex else { return }
        var next = workspace
        next.selection = index
        try commitTabs(next)
    }

    func moveTab(from source: Int, to destination: Int) throws {
        guard canChangeTabs, tabs.indices.contains(source), tabs.indices.contains(destination),
              source != destination else { return }
        var next = workspace
        let moved = next.tabs.remove(at: source)
        next.tabs.insert(moved, at: destination)
        guard let selected = next.tabs.firstIndex(where: { $0.id == selectedTabID }) else { return }
        next.selection = selected
        try commitTabs(next)
    }

    @discardableResult
    func clearAllTabs() throws -> UUID? {
        guard canClearAll else { return nil }
        let record = SendRecord(id: UUID(), destination: activeDestination, attemptedAt: Date(),
                                draft: Draft(), result: .cleared, clearedTabs: tabs)
        try saveRecord(record)
        historyFeedback = nil
        var next = workspace
        next.tabs = DraftTabs().tabs
        try commitTabs(next)
        return record.id
    }

    func canRestore(_ record: SendRecord) -> Bool {
        canChangeTabs && vacantCount > 0 && record.isLocalCopy &&
            (record.destination == nil || record.destination?.connection == connection)
    }

    func restore(_ id: UUID, slot: Int? = nil) throws {
        guard let record = recentSends.first(where: { $0.id == id }), canRestore(record) else { return }
        var next = workspace
        let free = workspace.vacant
        let sources = record.clearedTabs ?? [DraftTabs.Tab(record.draft)]
        let indices = sources.indices.filter { !sources[$0].draft.isEmpty && (slot == nil || slot == $0) }
        guard !indices.isEmpty else { return }
        guard indices.count <= free.count else {
            throw WriterError.validation("空きタブが足りません。復元する下書きを1件選んでください。")
        }
        let useOriginalSlots = record.clearedTabs != nil && indices.allSatisfy(free.contains)
        let targets = useOriginalSlots ? indices : Array(free.prefix(indices.count))
        for (source, target) in zip(indices, targets) {
            var copy = sources[source].draft
            copy.submissionID = nil
            copy.pendingPageID = nil
            copy.submissionPending = false
            if record.destination == nil && connection != nil {
                copy.tags = [:]
                copy.urls = [:]
            }
            next.tabs[target] = DraftTabs.Tab(copy)
            next.tabs[target].propertiesExpanded = sources[source].propertiesExpanded
        }
        if !targets.contains(next.selection) { next.selection = targets[0] }
        try commitTabs(next)
    }

    func opened() {
        guard connection != nil, schema?.needsRefresh() ?? true else { return }
        Task { await sync() }
    }
    func client() throws -> NotionClient {
        guard let connection, let target = activeDestination else { throw WriterError.validation("接続先がありません。") }
        try target.validate(connection)
        if let clientOverride { return try clientOverride() }
        guard let token = try Keychain.read(target.databaseID), !token.isEmpty else {
            throw WriterError.validation("メニューバーの「設定」でNotionに接続してください。")
        }
        return NotionClient(token: token)
    }
    func sync() async {
        guard !busy, !syncing, let connection, let target = activeDestination, Date() >= retryNotBefore else { return }
        syncing = true; let current = generation
        status = "プロパティを同期中…"; updated?()
        do {
            let result = try await client().fetchSchema(destination: target)
            guard current == generation else { syncing = false; updated?(); return }
            try store.write(result, name: cacheName(connection)); schema = result
            if !busy { status = target.name + " · " + (result.viewName.map { $0 + "の順序で同期済み" } ?? "同期済み") }
        } catch {
            if !busy { applyError(error) }
        }
        syncing = false; updated?()
    }
    func connect(database: String, token: String, confirm: (NotionDestination) -> Bool) async throws {
        guard !busy, !syncing, !importingImages else { throw WriterError.validation("処理が終わってから接続を変更してください。") }
        let id = try Connection.parseID(database)
        guard let uuid = UUID(uuidString: id) else { throw WriterError.validation("保存先を確認できません。") }
        let view = URLComponents(string: database.trimmingCharacters(in: .whitespacesAndNewlines))?
            .queryItems?.first(where: { $0.name == "v" })?.value
        let viewID = try view.map { value in
            guard let id = UUID(uuidString: try Connection.parseID(value)) else {
                throw WriterError.validation("ビューのリンクを確認してください。")
            }
            return id
        }
        if qa { throw WriterError.validation("プレビューではNotionに接続できません。") }
        let secret = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let credential: String
        if secret.isEmpty { credential = try Keychain.read(id) ?? "" } else { credential = secret }
        guard !credential.isEmpty else { throw WriterError.validation("この保存先の接続トークンを入力してください。") }
        syncing = true; changingDestination = true; updated?()
        defer { syncing = false; changingDestination = false; updated?() }
        let api = try clientOverride?() ?? NotionClient(token: credential)
        let (target, result) = try await api.discoverDestination(databaseID: uuid, viewID: viewID)
        guard confirm(target) else { throw CancellationError() }
        let candidate = target.connection
        let sameSource = connection == candidate
        try flush()
        let destinationDraftName = store.draftName(for: candidate)
        var next: DraftTabs
        if sameSource {
            next = workspace
        } else if let existing = try store.read(DraftTabs.self, name: destinationDraftName) {
            next = existing
        } else if connection == nil && !(tabs + workspace.overflow).contains(where: { $0.draft.submissionPending }) {
            next = workspace
            for index in next.overflow.indices {
                next.overflow[index].draft.tags = [:]
                next.overflow[index].draft.urls = [:]
            }
            for index in next.tabs.indices {
                next.tabs[index].draft.tags = [:]
                next.tabs[index].draft.urls = [:]
            }
        } else {
            next = DraftTabs()
        }
        if clientOverride == nil { try Keychain.save(credential, databaseID: id) }
        try store.write(result, name: cacheName(candidate))
        try store.write(next, name: destinationDraftName)
        try store.write(target, name: "destination")
        if !sameSource { draftRevision += 1 }
        generation += 1; activeDestination = target; schema = result; workspace = next
        status = target.name + " · 接続済み"
    }
    func submit(onAccepted: (() -> Void)? = nil) async {
        guard !busy, !importingImages, !changingDestination else { return }
        guard !draft.submissionPending else { status = pendingSaveMessage; updated?(); return }
        guard let target = activeDestination else {
            status = "設定でNotionに接続してください。プレビューのタグは送信されません。"
            updated?()
            return
        }

        let id = draft.submissionID ?? UUID()
        if let result = recentSends.first(where: { $0.id == id })?.result, result != .failed {
            status = result == .sent ? "この入力はすでにNotionに保存されています。" : pendingSaveMessage
            updated?()
            return
        }
        var snapshot = draft
        snapshot.submissionID = id
        let record = SendRecord(id: id, destination: target, attemptedAt: Date(), draft: snapshot, result: .failed)
        await deliver(record, to: target, tracksEditor: true, onAccepted: onAccepted)
    }

    func canRetry(_ record: SendRecord) -> Bool {
        canChangeTabs && (record.result == .failed || record.result == .uncertain) &&
            connection != nil && connection == record.destination?.connection
    }

    func retry(_ id: UUID, confirmedMissing: Bool) async {
        guard let record = recentSends.first(where: { $0.id == id }), canRetry(record), let target = activeDestination,
              record.result != .uncertain || confirmedMissing else { return }
        if let index = tabs.firstIndex(where: { $0.draft.submissionID == id }), index != selectedIndex {
            do { try selectTab(index) }
            catch { historyFeedback = error.localizedDescription; updated?(); return }
        }
        await deliver(record, to: target, tracksEditor: draft.submissionID == id, fromHistory: true)
    }

    private func saveRecord(_ record: SendRecord) throws {
        let otherRecords = recentSends.filter { $0.id != record.id }
        let next = Array(([record] + otherRecords).sorted { $0.attemptedAt > $1.attemptedAt }.prefix(historyLimit))
        try store.write(next, name: SendRecord.filename)
        recentSends = next
    }

    private func writeEditor(_ value: Draft) throws {
        var next = workspace
        next.current = value
        try persist(next)
    }

    private func persist(_ next: DraftTabs) throws {
        try store.write(next, name: store.draftName(for: connection))
        pendingSave?.cancel()
        pendingSave = nil
        workspace = next
    }

    private func deliver(_ source: SendRecord, to target: NotionDestination, tracksEditor: Bool,
                         fromHistory: Bool = false, onAccepted: (() -> Void)? = nil) async {
        var record = source
        var accepted = false
        defer {
            if accepted {
                sendingID = nil
                busy = false
            }
            updated?()
        }
        do {
            guard Date() >= retryNotBefore else { throw WriterError.validation("Notionの待機時間が終わってから送信してください。") }
            _ = try PagePayload.bodyWithImages(record.draft)
            guard !record.draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw WriterError.validation("文章を入力してください。")
            }
            let api = try client()
            record.attemptedAt = Date()
            record.draft.submissionPending = false
            record.draft.pendingPageID = nil
            record.result = .failed
            record.pageID = nil
            let previousInputs = recentPropertyInputs
            try saveRecord(record)
            if tracksEditor { try writeEditor(record.draft) }
            if !fromHistory {
                let input = RecentPropertyInput(draft: record.draft)
                var next = recentPropertiesByDestination
                let inputs = input.tags.isEmpty ? previousInputs : [input] + previousInputs
                next[store.draftName(for: target.connection)] = RecentPropertyInput.unique(inputs)
                try store.write(next, name: RecentPropertyInput.filename)
                recentPropertiesByDestination = next
            }
            busy = true
            accepted = true
            sendingID = record.id
            historyFeedback = nil
            status = "保存中…"
            onAccepted?()
            submissionStarted?()
            updated?()

            var fresh = try await api.fetchSchema(destination: target)
            let placeholder = "00000000-0000-0000-0000-000000000000"
            let placeholders = Dictionary(record.draft.images.map { ($0.id, placeholder) }, uniquingKeysWith: { first, _ in first })
            _ = try PagePayload.prepare(draft: record.draft, schema: fresh, uploadedImages: placeholders,
                                        destination: target)

            var uploadedImages: [String: String] = [:]
            var uploadedDuringSave = false
            for index in record.draft.images.indices {
                let image = record.draft.images[index]
                if let id = image.reusableUploadID() {
                    uploadedImages[image.id] = id
                    continue
                }
                status = "画像を送信中 \(index + 1)/\(record.draft.images.count)…"
                updated?()
                let data = try Data(contentsOf: ImageAttachments.url(for: image, root: store.root), options: .mappedIfSafe)
                let id = try await api.uploadImage(data: data, filename: image.localFile, contentType: image.contentType)
                uploadedDuringSave = true
                record.draft.images[index].uploadID = id
                record.draft.images[index].uploadExpiresAt = Date().addingTimeInterval(50 * 60)
                uploadedImages[image.id] = id
                try saveRecord(record)
                if tracksEditor { try writeEditor(record.draft) }
            }
            if uploadedDuringSave { fresh = try await api.fetchSchema(destination: target) }
            let delivery = try PagePayload.prepare(draft: record.draft, schema: fresh, uploadedImages: uploadedImages,
                                                   destination: target)
            status = "ページを保存中…"
            updated?()
            try store.write(fresh, name: cacheName(connection))
            schema = fresh
            if tracksEditor {
                var pending = record.draft
                pending.submissionPending = true
                try writeEditor(pending)
            }
            record.result = .uncertain
            try saveRecord(record)
            let page: NotionClient.CreatedPage
            do {
                page = try await api.createPage(payload: delivery.create, destination: target)
            } catch {
                if case WriterError.uncertain = error { throw error }
                record.result = .failed
                try saveRecord(record)
                if tracksEditor { try writeEditor(record.draft) }
                throw error
            }

            record.pageID = page.id
            try saveRecord(record)
            if tracksEditor {
                var pending = draft
                pending.pendingPageID = page.id
                try writeEditor(pending)
            }
            for (index, payload) in delivery.continuation.enumerated() {
                status = "本文を送信中 \(index + 2)/\(delivery.continuation.count + 1)…"
                updated?()
                try await api.appendChildren(to: page, payload: payload)
            }
            record.result = .sent
            try saveRecord(record)
            if tracksEditor {
                try writeEditor(Draft())
                draftRevision += 1
            }
            status = "Notionに保存しました"
            saved?()
        } catch {
            applyError(error)
            if tracksEditor, draft.pendingPageID != nil { status = pendingSaveMessage + "\n" + status }
            if fromHistory { historyFeedback = status }
            if accepted { submissionFailed?() }
        }
    }

    var pendingSaveMessage: String {
        if recentSends.contains(where: { $0.id == draft.submissionID && $0.result == .sent }) {
            return "Notionへの送信は完了しています。「保存結果を確認…」から下書きを閉じられます。"
        }
        if draft.pendingPageID != nil {
            return "Notionにページは作成済みです。本文が途中まで保存されている可能性があります。下書きは保持しています。"
        }
        return WriterError.uncertain.localizedDescription
    }
    func addImageFiles(_ urls: [URL], insert: ([DraftImage]) throws -> Void) async {
        await importImages(count: urls.count, insert: insert) { root in
            var images: [DraftImage] = []
            for url in urls { images.append(try ImageAttachments.importFile(url, root: root)) }
            return images
        }
    }
    func addImageData(_ data: Data, insert: ([DraftImage]) throws -> Void) async {
        await importImages(count: 1, insert: insert) { root in [try ImageAttachments.importData(data, name: "貼り付けた画像.png", root: root)] }
    }
    private func importImages(count: Int, insert: ([DraftImage]) throws -> Void,
                              _ importer: @escaping @Sendable (URL) throws -> [DraftImage]) async {
        guard count > 0, !busy, !importingImages, !changingDestination, !draft.submissionPending else { return }
        guard draft.images.count + count <= 100 else { status = "画像は100枚までです。"; updated?(); return }
        importingImages = true; status = "画像を追加中…"; updated?()
        defer { importingImages = false; updated?() }
        do {
            let root = store.root
            let draftGeneration = generation
            let images = try await Task.detached(priority: .userInitiated) { try importer(root) }.value
            guard generation == draftGeneration else {
                throw WriterError.validation("接続先が変わりました。画像をもう一度追加してください。")
            }
            try insert(images)
            try flush()
            status = "画像を\(images.count)枚追加しました"
        } catch { status = error.localizedDescription }
    }
    func addWebContent(_ source: WebClip.Source,
                       prepare: (WebClip.Source, URL, Int) async throws -> WebClip.Prepared = { source, root, limit in
                           try await Task.detached(priority: .userInitiated) {
                               try await WebClip.prepare(source, root: root, availableImages: limit)
                           }.value
                       },
                       insert: (WebClip.Prepared) throws -> Void) async {
        guard !busy, !importingImages, !changingDestination, !draft.submissionPending else { return }
        importingImages = true
        status = "Webの内容を取り込み中…"
        updated?()
        defer { importingImages = false; updated?() }
        do {
            let content = try await prepare(source, store.root, 100 - draft.images.count)
            guard !content.blocks.isEmpty else { throw WriterError.validation("貼り付ける本文がありません。") }
            if case .article = source, schema == nil, connection != nil { await sync() }
            try Task.checkCancellation()
            try insert(content)
            if case .article = source, let tag = webCollectionTag {
                selectTag(tag, in: &draft)
            }
            try flush()
            status = content.skippedImages == 0 ? "Webの内容を取り込みました"
                : "Webの内容を取り込みました。取得できなかった画像\(content.skippedImages)枚はリンクで残しています。"
        } catch {
            status = "Webの内容を取り込めませんでした。 " + error.localizedDescription
        }
    }

    func addVideo(_ url: URL, loadTitle: (YouTubeVideo) async throws -> String = { try await $0.loadTitle() },
                  canReplaceTitle: () -> Bool) async {
        guard !busy, !importingImages, !changingDestination, !draft.submissionPending else { return }
        let originalTitle = draft.title
        let originalURLProperty = sourceURLProperty?.id
        let originalURL = originalURLProperty.flatMap { draft.urls[$0] }
        importingImages = true
        status = "動画を取り込み中…"
        updated?()
        defer { importingImages = false; updated?() }

        do {
            let video = try YouTubeVideo(url: url)
            let title = try await loadTitle(video)
            try Task.checkCancellation()
            let urlProperty = sourceURLProperty?.id
            let currentURL = urlProperty.flatMap { draft.urls[$0] }
            guard canReplaceTitle(), draft.title == originalTitle, currentURL == originalURL,
                  (originalURLProperty == nil || originalURLProperty == urlProperty) else {
                throw WriterError.validation("タイトルまたはURLが編集中に変わりました。動画をもう一度取り込んでください。")
            }
            var next = draft
            next.title = title
            var missing: [String] = []
            if let urlProperty {
                next.urls[urlProperty] = video.sourceURL.absoluteString
            } else {
                missing.append("URL")
            }
            if let tag = webCollectionTag {
                selectTag(tag, in: &next)
            } else {
                missing.append("ネット収集情報")
            }
            next.submissionID = nil
            try writeEditor(next)
            status = missing.isEmpty ? "動画を取り込みました"
                : "動画を取り込みました。未入力: " + missing.joined(separator: "、")
        } catch {
            status = error.localizedDescription
        }
    }

    private var webCollectionTag: (String, String)? {
        let matches = visibleSchema.tags.flatMap { property in
            property.options.filter { $0.name == "ネット収集情報" }.map { (property.id, $0.id) }
        }
        return matches.count == 1 ? matches.first : nil
    }

    private func selectTag(_ tag: (propertyID: String, optionID: String), in draft: inout Draft) {
        if !(draft.tags[tag.propertyID] ?? []).contains(tag.optionID) {
            draft.tags[tag.propertyID, default: []].append(tag.optionID)
        }
    }

    private var conversationTag: (property: WriterProperty, option: TagOption)? {
        guard let property = visibleSchema.tags.first(where: { $0.name == "雑記" }),
              let option = property.options.first(where: { $0.name == "AI" }) else { return nil }
        return (property, option)
    }

    func addConversation(_ source: ConversationImport.Source,
                         loadChat: @escaping @Sendable (ConversationLink) async throws -> Transcript,
                         insert: (ConversationImport.Prepared, @escaping (Draft) throws -> Void) throws -> Void) async -> Bool {
        guard !busy, !importingImages, !changingDestination, !draft.submissionPending else { return false }
        importingImages = true
        status = "内容を取り込み中…"
        updated?()
        defer { importingImages = false; updated?() }

        do {
            let prepared = try await Task.detached(priority: .userInitiated) {
                try await ConversationImport.prepare(source, loadChat: loadChat)
            }.value
            if conversationTag == nil, connection != nil,
               schema == nil || visibleSchema.tags.contains(where: { $0.name == "雑記" }) {
                await sync()
            }
            try Task.checkCancellation()
            try insert(prepared) { [self] newDraft in
                var next = newDraft
                if let (property, option) = conversationTag {
                    selectTag((property.id, option.id), in: &next)
                }
                next.submissionID = nil
                try writeEditor(next)
            }
            status = "本文に取り込みました"
            return true
        } catch is CancellationError {
            status = "取り込みをキャンセルしました。"
            return false
        } catch {
            status = error.localizedDescription
            return false
        }
    }

    private func applyError(_ error: Error) {
        if case WriterError.api(_, _, let retry) = error, let retry { retryNotBefore = Date().addingTimeInterval(TimeInterval(max(0, retry))) }
        status = error.localizedDescription
    }
    func resolvePending(discard: Bool) throws {
        guard !busy, !changingDestination else { return }
        guard draft.submissionPending else { return }
        var next = draft
        if var record = recentSends.first(where: { $0.id == draft.submissionID }) {
            guard discard || record.result != .sent else {
                throw WriterError.validation("この送信は完了しています。下書きを閉じる操作を選んでください。")
            }
            record.result = discard ? .sent : .failed
            if !discard { record.pageID = nil }
            try saveRecord(record)
        } else if discard {
            try store.write(draft, name: "confirmed-saved-draft")
        }
        if discard {
            next = Draft()
        } else {
            next.submissionPending = false
            next.pendingPageID = nil
        }
        try writeEditor(next)
        if discard { draftRevision += 1 }
        status = "保存結果を確認しました"; updated?()
    }
}
private func cacheName(_ connection: Connection?) -> String {
    "schema-" + (connection.map { $0.databaseID + "-" + $0.dataSourceID } ?? "offline")
}
