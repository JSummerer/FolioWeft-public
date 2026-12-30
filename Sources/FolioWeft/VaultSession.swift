import Foundation
import FolioWeftCore
import Observation
import class PDFKit.PDFSelection

enum ReaderError: LocalizedError {
    case missingFile(VaultPath)
    case unreadablePDF(String)
    case unavailablePage(Int)
    case selectionOutsidePage
    case selectionNeedsConfirmation
    case noPage
    case blockedRename(String)

    var errorDescription: String? {
        switch self {
        case .missingFile(let path): "The file is missing from this vault: \(path.value)"
        case .unreadablePDF(let name): "“\(name)” could not be opened as an unlocked PDF."
        case .unavailablePage(let page): "Page \(page) is unavailable in this PDF."
        case .selectionOutsidePage: "Select text on the current page only, or clear the selection to save this page."
        case .blockedRename(let reason): reason
        case .selectionNeedsConfirmation: "The previous selection couldn’t be restored. Select the passage again or confirm saving the whole page."
        case .noPage: "Open a PDF page before saving a passage."
        }
    }
}

@MainActor
@Observable
final class VaultSession {
    let root: URL
    private let reading: WorkspaceReader
    var reader: PDFReader { reading.pdf }
    let filing: FilingSession
    let explanation: ExplanationSession
    let suggestionHistory: SuggestionHistory
    let workspace: WorkspaceContinuity?
    let returnReading = ReturnReading()
    private(set) var judgments: OwnerJudgments?
    private(set) var judgmentUndo: JudgmentUndo?
    var showingSourceUses = false
    private let files: VaultTransaction
    private let writer: VaultWriter
    private let index: VaultIndex
    private let moves: VaultMoves

    private var listing: WorkspaceListing
    private var refreshTask: Task<Void, Never>?
    var isRefreshing: Bool { refreshTask != nil }
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var reconcileRequested = false
    @ObservationIgnored private var suggestionAfterSave: UUID?
    private(set) var indexingEdits: Set<VaultPath> = []
    private var pendingPDFs: Set<VaultPath> {
        indexingEdits.filter { $0.name.lowercased().hasSuffix(".pdf") }
    }
    private let publisher = WorkspacePublication()
    @ObservationIgnored private var pdfIndexTask: Task<Void, Never>?
    @ObservationIgnored private var running = false
    private(set) var remainingPDFs = 0
    private(set) var pdfIndexWarning: String?
    private var pdfImport: Task<Bool, Never>?
    var isImportingPDF: Bool { pdfImport != nil }
    /// Set while another vault opens. An import would land in the one being left.
    var holdsImports = false
    var canAddPDFs: Bool { running && !holdsImports && !isImportingPDF }
    private var tabs: [VaultPath: EditorTab] = [:]
    private var historyNoteIDs: Set<UUID> = []
    private var candidateFolders: [VaultPath] = []
    var skippedNotes: [VaultPath] { listing.skippedNotes }
    /// New after every refresh and every note. Views that verify something check again.
    private(set) var connectionsVersion = UUID()
    /// Search results for the active note belong to this version. It stays if a
    /// refresh finds nothing new, so that a search or comparison stays open.
    private(set) var resultsVersion = UUID()
    /// What was known when the connections were loaded. Nil if they need another look.
    @ObservationIgnored private var connectionsSource:
        (publication: UUID, history: VaultMoves.WorkspaceHistory, judgments: OwnerJudgments)?
    @ObservationIgnored private(set) var history: VaultMoves.WorkspaceHistory?
    private(set) var linkIssues: [IndexIssue] = []
    let librarySearch: LibrarySearch
    var fileTree: VaultFileTree { listing.fileTree }
    var graph: IndexedGraph { listing.graph }
    private(set) var tabPaths: [VaultPath] = []
    private(set) var activeTabPath: VaultPath?
    private(set) var activeNote: NoteDocument?
    private(set) var graphTab = GraphTabState.closed
    private(set) var graphScope = GraphScope.global
    var graphDimension = GraphDimension.flat
    private var navigationHistory = WorkspaceHistory()
    private(set) var connections: [IndexedConnection] = []
    private(set) var recentActivity: [VaultActivity] = []
    private(set) var sourceQuestions: [SourceQuestion] = []
    private(set) var leftInInbox: VaultPath?
    var quickCapture: QuickCaptureDraft? {
        didSet {
            oldValue?.textChanged = nil
            quickCapture?.textChanged = { [weak self] in self?.draftChanged() }
            if oldValue != nil, quickCapture == nil { workspace?.updateDrafts(recoveryDrafts) }
        }
    }
    var error: String?
    struct ReasonLocation: Hashable {
        let tabID: UUID?
        let sourceID: UUID?
        let unregisteredPath: VaultPath?
        let digest: String
        let page: Int
    }

    private var reasons: [ReasonLocation: String] = [:]
    var reasonLocation: ReasonLocation? {
        guard let path = reader.source, let digest = reader.digest else { return nil }
        return ReasonLocation(tabID: activeTabPath.flatMap(tabID), sourceID: reading.sourceID,
                              unregisteredPath: reading.sourceID == nil ? path : nil, digest: digest, page: reader.page)
    }

    var captureReason: String {
        get { reasonLocation.flatMap { reasons[$0] } ?? "" }
        set {
            guard let location = reasonLocation else { return }
            reasons[location] = newValue.isEmpty ? nil : newValue
        }
    }

    /// The first rename or passage enters a PDF in the catalog. Its waiting reasons get the new identity.
    private func registerReasons() {
        let waiting = reasons.filter { $0.key.unregisteredPath != nil }
        guard !waiting.isEmpty, let sources = try? WorkspaceReader.catalog(in: files).sources else { return }
        for (key, reason) in waiting {
            guard let id = sources.first(where: { $0.path == key.unregisteredPath })?.id else { continue }
            reasons[key] = nil
            let registered = ReasonLocation(tabID: key.tabID, sourceID: id, unregisteredPath: nil, digest: key.digest, page: key.page)
            if reasons[registered] == nil { reasons[registered] = reason }
        }
    }

    /// The cold scan and journal recovery can take seconds on a large vault.
    /// Make notes and citations available before indexing selectable PDF text.
    static func open(root: URL, model: (any LocalModelProvider)? = LMStudioModel(),
                     models: ModelPreferences? = nil,
                     historyDirectory: URL? = nil, workspace: WorkspaceContinuity? = nil,
                     progress: VaultIndex.RebuildObserver? = nil) async throws -> VaultSession {
        let directory = workspace?.directory
        let (index, moves, questions, listing, history, resume) = try await Task.detached(priority: .userInitiated) {
            try VaultTransaction(root: root).prepareForOpening()
            let index = try VaultIndex(root: root)
            let moves = try VaultMoves(index: index)
            var resume = WorkspaceResume.load(root: root, directory: directory)
            let questions = try resume.reconcileSources(using: moves)
            let history = SuggestionHistory(index: index, directory: historyDirectory)
            _ = try? history.level() // Expire old records even if the owner paused collection.
            let folders = try index.openNotes(reusingPDFs: resume.record.pdfCheckpoint, reporting: progress)
            let listing = try WorkspaceListing(index: index, folders: folders)
            try resume.prepare(root: root, graph: listing.graph)
            return (index, moves, questions, listing, history, resume)
        }.value
        return try VaultSession(root: root, index: index, moves: moves, questions: questions, listing: listing,
                                model: model, models: models,
                                history: history, workspace: workspace, resume: resume)
    }

    private init(root: URL, index: VaultIndex, moves: VaultMoves, questions: [SourceQuestion], listing: WorkspaceListing,
                 model: (any LocalModelProvider)?, models: ModelPreferences?,
                 history: SuggestionHistory,
                 workspace: WorkspaceContinuity?, resume: WorkspaceResume) throws {
        let root = try VaultWriteGate.verifiedRoot(root)
        self.root = root
        files = try VaultTransaction(root: root)
        reading = WorkspaceReader(files: files)
        writer = try VaultWriter(root: root)
        self.index = index
        librarySearch = LibrarySearch(index: index)
        suggestionHistory = history
        self.workspace = workspace
        self.listing = listing
        self.moves = moves
        let folders = try models.map { try $0.route($0.filing) }
        let notes = try models.map { try $0.route($0.comparison) }
        filing = try FilingSession(index: index, model: folders == nil ? model : folders?.local,
                                   publisher: publisher, reviewedModel: folders?.destination)
        explanation = try ExplanationSession(index: index, model: notes == nil ? model : notes?.local,
                                              comparison: notes?.destination)
        sourceQuestions = questions
        try rebuild(prepared: listing)
        var saved = resume
        saved.pruneSavedDrafts(noteIDs: historyNoteIDs)
        try workspace?.begin(&saved)
        if !restoreWorkspace(saved), let initialNote = listing.firstNote {
            do {
                try openNote(initialNote.path)
            } catch {
                report(error, action: "Couldn’t open “\(initialNote.title)”.")
            }
        }
        if let path = saved.deferredRepair {
            if isDirty(path) {
                error = "A PDF moved. Save or discard the draft for “\(path.name)”, then refresh the vault to repair its links."
            } else {
                requestRefresh()
            }
        }
        if let warning = saved.deferredWarning { error = warning }
        running = true
        indexPendingPDFs()
        returnReading.begin(in: self)
        filing.resumePendingChecks()
    }

    private func restoreWorkspace(_ saved: WorkspaceResume) -> Bool {
        let layout = saved.record.layout
        let recovered = saved.drafts
        var positions: [UUID: EditorReadingPosition] = [:]
        for (path, tab, position) in saved.editors() {
            tabPaths.append(path)
            tabs[path] = tab
            positions[tab.id] = position
        }
        workspace?.writing?.restorePositions(positions)

        if let capture = recovered.capture {
            let context = capture.context.flatMap { path in
                capture.revision != nil && graph.node(at: path)?.revision == capture.revision ? path : nil
            }
            let draft = QuickCaptureDraft(capturedWith: context, noteID: context.flatMap { graph.node(at: $0)?.documentID }, id: capture.id)
            draft.text = capture.text
            quickCapture = draft
        }

        // Select only the final destination. Restoring a workspace never fills Back
        // with synthetic visits. The model is asked about the selected note alone.
        let preferred = [recovered.selected, layout?.selected].compactMap { $0 }.first { tabs[$0] != nil }
        if preferred == nil, recovered.notes.isEmpty, let page = layout?.standaloneReader {
            restoreReader(page, switchingTabs: true)
        }
        let selection = preferred ?? recovered.notes.first?.path ?? (reader.source == nil ? tabPaths.first : nil)
        if let selection, let tab = tabs[selection] {
            let note = saved.documents[selection]
            do {
                try activateNote((selection, note))
                let placement = tab.isDirty ? tab.reader : refreshCitationPlacement(tab.reader, for: note)
                restoreReader(placement, switchingTabs: true)
            } catch {
                report(error, action: "Couldn’t restore the selected note.")
            }
        }
        if let layout {
            graphTab = layout.graph
            graphScope = activeTabPath == nil ? .global : layout.scope
            graphDimension = layout.dimension ?? .flat
            if recovered.count > 0, graphTab.isSelected { graphTab = .background }
            if activeTabPath == nil, reader.source == nil, graphTab == .background { graphTab = .selected }
        }
        return activeTabPath != nil || reader.source != nil || graphTab.isSelected || layout?.tabs.isEmpty == true
    }

    @discardableResult
    func finishWorkspace() -> String? {
        workspace?.finish(layout: WorkspaceLayout(session: self, editors: tabs, reader: reading.placement),
                          pdfCheckpoint: index.pdfCheckpoint)
    }

    /// Changing where a comparison goes must not cause another filing request.
    func configureModels(_ next: ModelPreferences, replacing prior: ModelPreferences) throws {
        let folders = try next.route(next.filing)
        let notes = try next.route(next.comparison)
        if folders != (try prior.route(prior.filing)) {
            try filing.configure(index: index, route: folders)
            prepareFiling(requestSuggestion: false)
        }
        if notes != (try prior.route(prior.comparison)) {
            try explanation.configure(index: index, route: notes)
        }
    }

    func configureWorkspace(rememberTabs: Bool, keepDrafts: Bool) {
        workspace?.configure(rememberTabs: rememberTabs, keepDrafts: keepDrafts)
        if keepDrafts { workspace?.updateDrafts(recoveryDrafts) }
    }

    private func draftChanged() {
        workspace?.scheduleDrafts { [weak self] in self?.recoveryDrafts ?? WorkspaceDrafts() }
    }

    private var recoveryDrafts: WorkspaceDrafts {
        var drafts = WorkspaceDrafts()
        drafts.notes = tabPaths.compactMap { path in
            guard let tab = tabs[path], tab.isDirty else { return nil }
            return .init(path: path, saved: tab.saved, text: tab.text)
        }
        if let activeTabPath, isDirty(activeTabPath) { drafts.selected = activeTabPath }
        if let capture = quickCapture, capture.hasText {
            drafts.capture = .init(id: capture.id, text: capture.text, context: capture.capturedWith,
                                   revision: capture.capturedWith.flatMap { graph.node(at: $0)?.revision })
        }
        return drafts
    }

    func title(for path: VaultPath) -> String {
        graph.node(at: path)?.title ?? (path.name as NSString).deletingPathExtension
    }

    var editorText: String {
        get {
            guard let path = activeTabPath else { return "" }
            return tabs[path]?.text ?? ""
        }
        set {
            guard let path = activeTabPath, let id = tabID(for: path) else { return }
            edit(newValue, at: path, tab: id, external: true)
        }
    }

    func draft(at path: VaultPath, tab: UUID) -> String? {
        guard let item = tabs[path], item.id == tab else { return nil }
        return item.text
    }

    /// Window focus can change before a text callback reaches the session.
    /// A closed and reopened path belongs to a different editing lifetime.
    func edit(_ text: String, at path: VaultPath, tab id: UUID, external: Bool = false) {
        guard let tab = tabs[path], tab.id == id, !tab.text.sameUTF8(text) else { return }
        let wasDirty = tab.isDirty
        returnReading.editing(path, active: activeTabPath)
        let matchesSaved = tab.updateLiveText(text)
        if matchesSaved != tab.matchesSavedBytes {
            tabs[path]?.applyMatchesSaved(matchesSaved)
        } else if external {
            tabs[path]?.bumpExternalRevision()
        }
        if isDirty(path) { draftChanged() }
        else { workspace?.updateDrafts(recoveryDrafts) }
        guard activeTabPath == path else { return }
        if !wasDirty {
            leftInInbox = nil
            filing.noteEdited()
        } else if !isDirty(path) {
            prepareFiling(requestSuggestion: false)
        }
    }

    func hasConflict(at path: VaultPath) -> Bool { tabs[path]?.hasConflict == true }

    var activeHistoryID: UUID? {
        guard let note = activeNote, let id = note.metadata.id else { return nil }
        return historyNoteIDs.contains(id) || note.metadata.isCapture ? id : nil
    }

    func tabID(for path: VaultPath) -> UUID? { tabs[path]?.id }
    func path(forTab id: UUID) -> VaultPath? { tabPaths.first { tabs[$0]?.id == id } }
    func readerPosition(for path: VaultPath) -> ReaderLocation? {
        path == activeTabPath ? (reader.source == nil ? nil : reading.location) : tabs[path]?.reader?.location
    }
    func isDirty(_ path: VaultPath) -> Bool { tabs[path]?.isDirty == true }
    var hasUnsavedChanges: Bool {
        quickCapture?.hasText == true || tabs.values.contains(where: \.isDirty)
    }

    /// Only take this byte-exact snapshot at a vault switch. A discard choice
    /// can't cover edits delivered while the next vault is opening.
    struct PendingDrafts: Equatable {
        let notes: [VaultPath: Data]
        let capture: Data?
    }

    var pendingDrafts: PendingDrafts {
        PendingDrafts(notes: drafts.mapValues { Data($0.utf8) },
                      capture: quickCapture.flatMap { $0.hasText ? Data($0.text.utf8) : nil })
    }

    var editorConflict: Bool {
        guard let path = activeTabPath else { return false }
        return isDirty(path) && tabs[path]?.hasConflict == true
    }

    // Take the snapshot on departure so scrolling through PDF pages does
    // not fill Back with individual page turns. Refreshes never add visits.
    private var place: WorkspaceHistory.Place {
        .init(tab: activeTabPath.flatMap(tabID), reader: reader.source == nil ? nil : reading.placement,
              graph: graphTab.isSelected ? graphScope : nil)
    }

    /// Lightweight identity of the current place for Back/Forward matching
    /// without querying PDFKit text selections or hashing bookmarks in SwiftUI `body`.
    private var navigationPlace: WorkspaceHistory.Place {
        .init(tab: activeTabPath.flatMap(tabID),
              reader: reader.source == nil ? nil : reading.location.map { ReaderPlacement(location: $0, citation: nil) },
              graph: graphTab.isSelected ? graphScope : nil)
    }

    private func display(_ scope: GraphScope?) {
        librarySearch.endNavigation()
        if let scope {
            graphTab = .selected
            graphScope = scope
        } else if graphTab.isSelected {
            graphTab = .background
        }
    }

    private func visit(graph scope: GraphScope? = nil, _ open: () throws -> Void) rethrows {
        let origin = place
        try open()
        display(scope)
        navigationHistory.visit(from: origin, to: navigationPlace)
    }

    func showGraph(_ scope: GraphScope? = nil, dimension: GraphDimension? = nil) {
        if let dimension { graphDimension = dimension }
        visit(graph: scope ?? graphScope) {}
    }

    func revealReader() {
        if graphTab.isSelected { visit {} }
    }

    func closeGraph() {
        graphTab = .closed
        graphScope = .global
        graphDimension = .flat
        navigationHistory.removeVisits { $0.graph != nil }
        selectRemainingTab()
    }

    private func selectRemainingTab() {
        guard activeTabPath == nil, reader.source == nil, !graphTab.isSelected else { return }
        if let path = tabPaths.last {
            selectTab(path)
        } else if graphTab == .background {
            graphTab = .selected
        }
    }

    func navigationTarget(_ direction: WorkspaceHistory.Direction) -> WorkspaceHistory.Place? {
        navigationHistory.destination(direction, from: navigationPlace)
    }

    func navigate(_ direction: WorkspaceHistory.Direction) {
        guard let destination = navigationTarget(direction) else { return }
        let origin = place
        do {
            // Validate explicit history jumps before replacing the editor.
            // A missing file or page must not consume Back or Forward.
            let path = destination.tab.flatMap(path(forTab:))
            let target = try path != activeTabPath ? path.map { try readTab($0) } : nil
            let document = target == nil ? activeNote : target?.document
            let placement = path.map(isDirty) == true || document == nil ? destination.reader
                : refreshCitationPlacement(destination.reader, for: document)
            let prepared = try placement.map(reading.prepareVisit)
            if let target {
                try activateNote(target)
            } else if path == nil, let path = activeTabPath {
                tabs[path]?.reader = reading.placement
                clearActiveNote()
            }
            if let prepared {
                reading.show(prepared, citation: placement?.citation)
            } else {
                restoreReader(nil, switchingTabs: true)
            }
            display(destination.graph)
            navigationHistory.didNavigate(direction, from: origin)
        } catch {
            report(error, action: "Couldn’t open this location.")
        }
    }

    func selectTab(_ path: VaultPath) {
        guard tabs[path] != nil else { return }
        do {
            try visit { try openNote(path) }
        } catch {
            report(error, action: "Couldn’t open “\(title(for: path))”.")
        }
    }

    @discardableResult
    func closeTab(_ path: VaultPath) -> Bool {
        guard !isDirty(path) else { return false }
        discardChangesAndCloseTab(path)
        return true
    }

    /// Stops at a tab with unsaved changes and returns it. Call it again once the owner has decided.
    func closeOtherTabs(keeping kept: VaultPath, sparing: (UUID?) -> Bool = { _ in false }) -> VaultPath? {
        tabPaths.first { $0 != kept && !sparing(tabID(for: $0)) && !closeTab($0) }
    }

    func discardChangesAndCloseTab(_ path: VaultPath) {
        guard let position = tabPaths.firstIndex(of: path), let removed = tabs.removeValue(forKey: path) else { return }
        reasons = reasons.filter { $0.key.tabID != removed.id }
        tabPaths.remove(at: position)
        if removed.isDirty { workspace?.updateDrafts(recoveryDrafts) }
        navigationHistory.removeVisits { $0.tab == removed.id }
        guard path == activeTabPath else { return }
        activeTabPath = nil
        if tabPaths.isEmpty {
            clearActiveNote()
            graphScope = .global
            reading.citation = nil
            selectRemainingTab()
        } else {
            // The neighbor restores its own placement. It may still be using
            // the same PDF, so don't blank the reader in between.
            do {
                try openNote(tabPaths[min(position, tabPaths.count - 1)])
            } catch {
                report(error, action: "Couldn’t open the next tab.")
            }
        }
    }

    private func clearActiveNote() {
        returnReading.stop()
        activeTabPath = nil
        activeNote = nil
        connections = []
        linkIssues = []
        leftInInbox = nil
        filing.clear()
    }

    func discardAllChanges() {
        for path in tabPaths {
            guard let tab = tabs[path], tab.isDirty else { continue }
            tabs[path]?.discard()
        }
        if quickCapture != nil { quickCapture = nil }
        else { workspace?.updateDrafts(recoveryDrafts) }
    }

    @discardableResult
    func saveEditor() -> Bool {
        guard let path = activeTabPath else { return true }
        return saveTab(path)
    }

    @discardableResult
    func saveTab(_ path: VaultPath) -> Bool { saveEditors([path]) }

    /// Keep a Save shortcut responsive while the PDF transaction owns the
    /// writer. The tab stays unsaved until the exact requested edit commits.
    /// Closing a tab uses saveTab instead and always waits for durability.
    @discardableResult
    func saveAndContinueEditing(_ path: VaultPath) -> Bool {
        if isImportingPDF, let tab = tabs[path], tab.isDirty, !tab.hasConflict {
            tabs[path]?.queuedSave = tab.text
            return true
        }
        return saveEditors([path], continuing: true)
    }

    @discardableResult
    func saveAllEditors() -> Bool {
        guard saveEditors(tabPaths) else { return false }
        // Saving can show that another open note has changed or vanished on disk.
        if let path = tabPaths.first(where: hasConflict) {
            showConflict(at: path)
            return false
        }
        return quickCapture?.hasText != true || saveQuickCapture()
    }

    @discardableResult
    func reloadEditor() -> Bool {
        guard let path = activeTabPath else { return false }
        do {
            guard let note = try loadCurrentNote(at: path) else {
                discardChangesAndCloseTab(path)
                return true
            }
            tabs[path]?.reload(note)
            workspace?.updateDrafts(recoveryDrafts)
        } catch {
            report(error, action: "Couldn’t reload this note. The draft is still open.")
            return false
        }
        do {
            try rebuild(requestSuggestion: true)
        } catch {
            report(error, action: "The note was reloaded. Refresh the vault to update search.")
        }
        return true
    }

    @discardableResult
    func saveEditorAsCopy() -> Bool {
        guard let original = activeTabPath, isDirty(original) else { return false }
        let copy: VaultPath
        do {
            copy = try publisher.write {
                try writer.copyNote(markdown: editorText, from: original, openedBytes: tabs[original]?.expected,
                                    reserving: Set(tabPaths))
            }
        } catch {
            report(error, action: "Couldn’t save a copy of the draft.")
            return false
        }
        do {
            try visit { try openNote(copy, requestSuggestion: false) }
            if let note = try? loadCurrentNote(at: original) {
                tabs[original]?.reload(note)
                workspace?.updateDrafts(recoveryDrafts)
            } else {
                discardChangesAndCloseTab(original)
            }
            try rebuild()
        } catch {
            report(error, action: "The draft copy was saved. Refresh the vault to update search.")
        }
        return true
    }

    func noteTemplates(fromGraph: Bool) -> [NoteTemplate] {
        var options: [NoteTemplate] = [.blank, .question]
        guard !fromGraph else { return options }
        // A just-saved tab can be ahead of the published activeNote.
        if let path = activeTabPath, let tab = tabs[path], !tab.hasConflict {
            options.append(.linkedIdea(path: path, saved: tab.saved))
        }
        if let source = reader.source, let bytes = reader.bytes {
            options.append(.readingNote(source: source, page: reader.page, bytes: bytes))
        }
        return options
    }

    func loadTemplates() async throws -> MarkdownTemplates {
        let task = Task.detached(priority: .userInitiated) { [writer] in try writer.loadTemplates() }
        return try await EditorRefresh.result(of: task).get()
    }

    func saveTemplate(
        id: UUID?, named name: String, markdown: String, in templates: MarkdownTemplates
    ) throws -> (templates: MarkdownTemplates, saved: MarkdownTemplate) {
        try publisher.write { try writer.saveTemplate(id: id, named: name, markdown: markdown, in: templates) }
    }

    func deleteTemplate(id: UUID, in templates: MarkdownTemplates) throws -> MarkdownTemplates {
        try publisher.write { try writer.deleteTemplate(id: id, in: templates) }
    }

    @discardableResult
    func createNote(named name: String, in folder: VaultPath?, template: NoteTemplate = .blank) throws -> VaultPath {
        let path = try publisher.write {
            try writer.createNote(named: name, in: folder, template: template, reserving: Set(tabPaths))
        }
        openNewNote(path)
        return path
    }

    @discardableResult
    func createFolder(named name: String, in parent: VaultPath?, forFiling: Bool = false) throws -> VaultPath {
        if forFiling, let path = VaultPath((parent.map { $0.value + "/" } ?? "") + name.trimmingCharacters(in: .whitespacesAndNewlines)),
           VaultMoves.filingFolders(in: [path]).isEmpty {
            throw VaultWriterError.reservedFolder(path)
        }
        let path = try publisher.write { try writer.createFolder(named: name, in: parent) }
        requestRefresh()
        return path
    }

    /// Creating a folder is no filing decision. The review has to know it before it can be chosen.
    func folderReadyForFiling() async {
        await refreshTask?.value
        await filing.preparation?.value
    }

    func beginQuickCapture(fromGraph: Bool) {
        guard quickCapture == nil else { return }
        let note = fromGraph ? nil : activeNote
        quickCapture = QuickCaptureDraft(capturedWith: note?.path, noteID: note?.metadata.id)
    }

    /// Keep a failed draft in the sheet. Once committed, a later refresh failure must
    /// not invite a second capture of the same text.
    @discardableResult
    func saveQuickCapture() -> Bool {
        guard let draft = quickCapture, draft.hasText else { return false }
        let path: VaultPath
        do {
            path = try publisher.write {
                try writer.captureText(draft.text, capturedWith: draft.capturedWith, capturedWithID: draft.noteID,
                                       reserving: Set(tabPaths), id: draft.id)
            }
        } catch {
            draft.error = error.localizedDescription
            return false
        }
        quickCapture = nil
        openNewNote(path)
        return true
    }

    func closePDF() {
        showingSourceUses = false
        visit {
            restoreReader(nil)
            if let path = activeTabPath { tabs[path]?.reader = nil }
        }
        selectRemainingTab()
    }

    private var drafts: [VaultPath: String] {
        tabs.compactMapValues { $0.isDirty ? $0.text : nil }
    }

    private var hasEditorDraft: Bool { activeTabPath.map(isDirty) ?? false }

    var foldersForActiveNote: [VaultPath] {
        guard let activeNote else { return [] }
        return filing.review?.folders ?? candidateFolders.filter { $0 != activeNote.path.parent }
    }

    private var requiresFilingReview: Bool {
        activeNote.map(filing.requiresReview) ?? false
    }

    var canFileActiveNote: Bool {
        guard let note = activeNote, !hasEditorDraft, !indexingEdits.contains(note.path),
              !filing.preparationFailed else { return false }
        return !requiresFilingReview || filing.review?.path == note.path
    }

    func moveActiveNote(to folder: VaultPath) {
        guard let note = activeNote, canFileActiveNote else { return }
        if filing.review != nil {
            chooseFiling(.folder(folder))
            return
        }
        guard canRelocateTab(from: note.path, to: destination(of: note.path, in: folder)) else { return }
        let destination: VaultPath
        do {
            destination = try publisher.write {
                try moves.protecting(drafts).move(note.path, to: folder, expectedMarkdown: note.markdown)
            }
        } catch {
            report(error, action: "Couldn’t move the note.")
            return
        }
        showMovedNote(from: note.path, to: destination, successMessage: "The note was moved.")
    }

    func chooseFiling(_ decision: FilingDecision) {
        guard canFileActiveNote, let review = filing.review, activeNote?.path == review.path else { return }
        if case .folder(let folder) = decision,
           !canRelocateTab(from: review.path, to: destination(of: review.path, in: folder)) { return }
        if case .leaveInInbox = decision, let folder = review.returnToInbox,
           !canRelocateTab(from: review.path, to: destination(of: review.path, in: folder)) { return }
        let resolution: FilingResolution
        do {
            resolution = try publisher.write { try filing.choose(decision, for: review, protecting: drafts) }
        } catch {
            if error as? FilingError == .staleReview || error as? VaultTransactionError == .notesChanged {
                filing.clear()
                scheduleRefresh()
            }
            report(error, action: "Couldn’t save the filing choice.")
            return
        }
        showMovedNote(from: review.path, to: resolution.path, successMessage: "The filing choice was saved.")
        if case .leaveInInbox = decision { leftInInbox = resolution.path }
    }

    /// The version of a note that the owner has in front of them. A tab can be ahead of the index.
    func revision(of path: VaultPath) -> String? {
        tabs[path].map { SourceObservation(path: path, bytes: $0.expected).sha256 } ?? graph.node(at: path)?.revision
    }

    /// Known before the owner types a new name. Saving checks it again.
    func renameObstacle(_ path: VaultPath) -> String? {
        do { try moves.canRename(path) } catch { return error.localizedDescription }
        return nil
    }

    /// Throws, so that the dialog can keep the name the owner typed.
    func renameNote(_ path: VaultPath, to name: String, revision: String?) throws {
        guard let revision else { throw VaultMovesError.missingNote(path) }
        let destination = try VaultMoves.renamed(path, to: name)
        guard !indexingEdits.contains(path) else {
            throw ReaderError.blockedRename("Wait for the last save to reach the index, then try again.")
        }
        if let problem = relocationProblem(from: path, to: destination) { throw ReaderError.blockedRename(problem) }
        let renamed = try publisher.write {
            try moves.protecting(drafts).renameNote(
                path, to: name, expectedRevision: revision)
        }
        guard renamed != path else { return }
        let left = leftInInbox == path
        showMovedNote(from: path, to: renamed, successMessage: "The note was renamed.")
        if left { leftInInbox = renamed }
    }

    /// The notes whose links stop working without this one.
    func notesLinking(to path: VaultPath) -> Int {
        Set(graph.edges.lazy.filter { $0.to == path && $0.from != path }.map(\.from)).count
    }

    /// The tab closes with the note, and what was typed there with it.
    func trashObstacle(_ path: VaultPath) -> String? {
        if let problem = relocationProblem(from: path, to: path) { return problem }
        // The tab can have read a newer file than the one the graph and the question describe.
        guard graph.node(at: path)?.revision == revision(of: path) else {
            return "“\(title(for: path))” has just changed. Try again in a moment."
        }
        guard let tab = tabID(for: path), let page = reasons.keys.filter({ $0.tabID == tab }).map(\.page).min() else { return nil }
        return "The reason you typed beside “\(title(for: path))” for page \(page) is not saved yet. Save the passage or clear the reason first."
    }

    func trashNote(_ path: VaultPath, revision: String?, using trash: (URL) throws -> Void = VaultMoves.systemTrash) {
        if let obstacle = trashObstacle(path) {
            error = obstacle
            return
        }
        do {
            guard let revision else { throw VaultMovesError.missingNote(path) }
            try publisher.write { try moves.trashNote(path, expectedRevision: revision, using: trash) }
        } catch {
            report(error, action: "Couldn’t move the note to the Trash.")
            return
        }
        if leftInInbox == path { leftInInbox = nil }
        discardChangesAndCloseTab(path)
        do {
            try rebuild()
        } catch {
            report(error, action: "The note is in the Trash. Refresh the vault to update search.")
        }
    }

    func undoMove(_ activity: VaultActivity) {
        guard case .move(let move) = activity.event, canRelocateTab(from: move.to, to: move.from) else { return }
        let restored: VaultPath
        do {
            restored = try publisher.write { try moves.protecting(drafts).undo(activity.id) }
        } catch {
            report(error, action: move.isRename ? "Couldn’t undo the rename." : "Couldn’t undo the move.")
            return
        }
        showMovedNote(from: move.to, to: restored,
                      successMessage: move.isRename ? "The rename was undone." : "The move was undone.")
    }

    func renameCurrentPDF(to filename: String) {
        guard let path = reader.source, let bytes = reader.bytes else { return }
        let page = reader.page
        let destination: VaultPath
        do {
            destination = try publisher.write {
                try moves.protecting(drafts).renamePDF(path, to: filename, expectedSourceBytes: bytes)
            }
        } catch {
            report(error, action: "Couldn’t rename the PDF.")
            return
        }
        followRename(from: path, to: destination)
        do {
            let previous = graph.node(at: path)
            sourceQuestions = try publisher.write { try moves.protecting(drafts).reconcileSources() }
            try rebuild(keeping: ReaderLocation(path: destination, page: page, sourceID: reading.sourceID))
            workspace?.graphMemory.relocate(from: previous, to: graph.node(at: destination))
        } catch {
            report(error, action: "The PDF was renamed. Refresh the vault to update its citations.")
        }
    }

    /// Reasons, the open tabs and Back may know the PDF by its former name only.
    private func followRename(from path: VaultPath, to destination: VaultPath) {
        for (key, reason) in reasons where key.unregisteredPath == path {
            reasons[key] = nil
            reasons[ReasonLocation(tabID: key.tabID, sourceID: nil, unregisteredPath: destination, digest: key.digest, page: key.page)] = reason
        }
        let sourceID = try? WorkspaceReader.catalog(in: files).sources.first { $0.path == destination }?.id
        relocateReaders(from: path, to: destination, sourceID: sourceID)
    }

    private func relocateReaders(from path: VaultPath, to destination: VaultPath, sourceID: UUID?) {
        // On most Mac disks a note can cite `paper.pdf` and mean `Paper.pdf`. Another file of that name stays itself.
        func isFormer(_ cited: VaultPath) -> Bool {
            if cited == path { return true }
            // Without a rename the citation is read from the note again, in its own spelling.
            guard path != destination, cited.value.caseInsensitiveCompare(path.value) == .orderedSame else { return false }
            do {
                let found = try files.resolvedPath(at: cited)
                return found == nil || found == destination
            } catch {
                return false
            }
        }
        reading.citation = reading.citation?.following(isFormer, to: destination, sourceID: sourceID)
        for tab in tabPaths {
            guard let reader = tabs[tab]?.reader else { continue }
            tabs[tab]?.reader = reader.following(isFormer, to: destination, sourceID: sourceID)
        }
        navigationHistory.relocateReaders { $0.following(isFormer, to: destination, sourceID: sourceID) }
    }

    func sourceAlternatives(for question: SourceQuestion) throws -> [SourceObservation] {
        try moves.sourceAlternatives(excluding: question.source.id).map { path in
            guard let bytes = try files.read(path) else { throw ReaderError.missingFile(path) }
            let candidate = SourceObservation(path: path, bytes: bytes)
            guard question.matchingPaths.contains(path) == (candidate.sha256 == question.source.sha256) else {
                throw VaultMovesError.staleSourceQuestion(question.source.id)
            }
            return candidate
        }
    }

    func resolveSource(_ question: SourceQuestion, to selection: SourceObservation?) {
        let current = reading.location
        let destination = selection?.path
        do {
            try publisher.write {
                try moves.protecting(drafts).resolveSource(question, to: destination, expectedSHA256: selection?.sha256)
            }
        } catch {
            report(error, action: "Couldn’t save the source choice.")
            return
        }
        do {
            sourceQuestions = try publisher.write { try moves.protecting(drafts).reconcileSources() }
            let relocated = current.flatMap { location in
                destination.map { path in
                    location.path == question.source.path
                        ? ReaderLocation(path: path, page: location.page, sourceID: question.source.id) : location
                }
            }
            try rebuild(keeping: relocated)
        } catch {
            report(error, action: "The source choice was saved. Refresh the vault to update its citations.")
        }
    }

    @discardableResult
    func open(_ node: IndexedNode, page: Int? = nil, asLocalGraph: Bool = false) -> Bool {
        forgetEarlierPlace()
        do {
            try visit(graph: asLocalGraph ? .local : nil) {
                switch node.kind {
                case .source:
                    try reading.open(node.path, page: page ?? (reader.source == node.path ? reader.page : 1))
                case .note:
                    try openNote(node.path)
                }
            }
            return true
        } catch {
            report(error, action: "Couldn’t open “\(node.title)”.")
            return false
        }
    }

    /// A result advertising a PDF page is a destination. Other entry points resume the tab.
    @discardableResult
    func openSearchResult(_ node: IndexedNode) -> Bool {
        let location = librarySearch.rows.first { $0.node == node }?.location
        return openSearchResult(node, at: location)
    }

    @discardableResult
    func openSearchResult(_ node: IndexedNode, at location: PassageLocation?) -> Bool {
        // The row is temporarily disabled while our own save is being indexed.
        guard !indexingEdits.contains(node.path), node.source.map(indexingEdits.contains) != true,
              location?.page.map({ indexingEdits.contains($0.source) }) != true else { return false }
        forgetEarlierPlace()
        do {
            try checkIndexedResult(node)
            if node.kind == .source {
                guard let location, let page = location.page else { return open(node) }
                let ready = try reading.prepare(page.source, page: page.number)
                guard page.source == node.path, ready.page.digest == location.pdfDigest else { throw EvidenceError.stale }
                visit { reading.show(ready) }
                reader.highlightSearch(terms: librarySearch.terms)
                return true
            }
            if let page = location?.page {
                guard graph.pdfReferences(to: page.source, page: page.number).links.contains(where: {
                    $0.note.path == node.path
                }) || (page.source == node.source && page.number == node.page) else { throw EvidenceError.stale }
            }
            var focus = location?.range
            if let range = focus, let tab = tabs[node.path], tab.isDirty {
                guard SourceObservation(path: node.path, bytes: tab.expected).sha256 == node.revision
                else { throw EvidenceError.stale }
                focus = try SavedPlace(block: range).position(saved: tab.saved, tab: tab, path: node.path)
            }
            try visit { try openNote(node.path, searchResult: node, location: location) }
            if let focus { focusEditor(node.path, at: focus) }
            if location?.pageIssue == .unresolved {
                error = "A citation for this passage couldn’t be resolved. Check the PDF name and page in the note."
            } else if location?.ambiguous == true {
                error = "This passage has more than one possible page. Choose a citation in the note to open its PDF."
            }
            return true
        } catch {
            report(error, action: "Couldn’t open “\(node.title)”.")
            return false
        }
    }

    /// Resolution can change after a refresh even when the Markdown did not.
    /// The tab loader also verifies the saved bytes before changing the workspace.
    private func checkIndexedResult(_ node: IndexedNode) throws {
        guard let current = graph.node(at: node.path),
              current.revision == node.revision, current.source == node.source, current.page == node.page
        else { throw EvidenceError.stale }
    }

    /// A place that was never shown belongs to an earlier click.
    private func forgetEarlierPlace() { workspace?.writing?.main.linkFocus = nil }

    private func focusEditor(_ path: VaultPath, at range: NSRange) {
        guard let tab = tabs[path], let writing = workspace?.writing else { return }
        let editor = writing.detached == tab.id ? writing.quick : writing.main
        // An open Find in Note keeps the editor where it is.
        editor.navigation = nil
        editor.linkFocus = EditorFocus(tabID: tab.id, paragraph: range, expectedText: tab.text)
    }

    func openCitation(_ link: NoteLink) {
        do {
            if link.fragment?.hasPrefix("page=") == true && link.editorPage == nil {
                error = "This PDF page link is incomplete. Check its address in Source."
                return
            }
            try visit { try reading.open(link.target, page: link.editorPage ?? 1) }
        } catch {
            report(error, action: "Couldn’t open the cited page.")
        }
    }

    /// Where the note that was open at capture is now. Its ID tells, if it had one then. Otherwise the first move
    /// in the app after the capture gave it one and tells which note had the name.
    func noteOpenAtCapture(of capture: NoteDocument) -> VaultPath? {
        if let path = capture.metadata.capturedWith, let id = capture.metadata.capturedWithID {
            let found = graph.nodes.filter { $0.documentID == id }.map(\.path)
            return found.count == 1 ? found[0] : found.first { $0 == path }
        }
        guard let path = capture.metadata.capturedWith, let time = capture.metadata.capturedAt else {
            return capture.metadata.capturedWith
        }
        let moves = recentActivity.reversed().lazy.compactMap { record -> VaultMove? in
            guard record.occurredAt > time else { return nil }
            switch record.event {
            case .move(let move), .undo(_, let move): return move
            default: return nil
            }
        }
        guard let move = moves.first(where: { $0.from == path }) else { return path }
        let found = graph.nodes.filter { $0.documentID == move.noteID }
        guard found.count == 1 else { return found.isEmpty ? nil : path }
        // Moves keep the creation date. A younger file took the name after the capture.
        let created = try? root.appendingPathComponent(found[0].path.value).resourceValues(forKeys: [.creationDateKey]).creationDate
        return created.map { $0 <= time.addingTimeInterval(1) } == true ? found[0].path : path
    }

    @discardableResult
    func openCapturedWith(_ path: VaultPath) -> Bool {
        do {
            try visit { try openNote(path) }
            return true
        } catch {
            report(error, action: "Couldn’t open “\(title(for: path))”.")
            return false
        }
    }

    @discardableResult
    func selectExplanation(first: VaultPath, second: VaultPath) -> Bool {
        guard pendingPDFs.isEmpty, !indexingEdits.contains(first), !indexingEdits.contains(second) else {
            error = "Wait for the saved links to update before explaining this connection."
            return false
        }
        guard !isDirty(first), !isDirty(second) else {
            error = "Save the drafts for these notes before explaining their connection."
            return false
        }
        explanation.select(first: first, second: second)
        return true
    }

    func addPDF(_ url: URL) { addPDFs([url]) }

    /// Adds one file after the other and opens the first that works.
    func addPDFs(_ urls: [URL]) {
        guard canAddPDFs, !urls.isEmpty else { return }
        let origin = place
        let revision = navigationHistory.revision
        pdfImport = Task {
            defer { pdfImport = nil }
            var opened = false
            // One message at the end instead of an alert for every file.
            var unsaved: [String] = [], problems: [String] = []
            for url in urls {
                do {
                    try Task.checkCancellation()
                    let saved = try await publisher.importPDF(from: url, using: writer)
                    guard !Task.isCancelled else { return false }
                    // Back may have brought the reader to the same page. Opening
                    // the PDF then would erase the owner's Forward destination.
                    let reveal = !opened && revision == navigationHistory.revision && origin.matches(place)
                    let earlier = error
                    if !presentImportedPDF(saved.path, input: saved.input, reveal: reveal) {
                        problems.append(error ?? "")
                        error = earlier
                    }
                    opened = true
                } catch {
                    guard !Task.isCancelled else { return false }
                    problems.append(Self.message(
                        for: error, action: urls.count == 1 ? "Couldn’t add the PDF." : "Couldn’t add “\(url.lastPathComponent)”."))
                }
                // A failed import must also release any waiting Save commands.
                let earlier = error
                if !saveQueuedEditors() {
                    unsaved.append(error ?? "")
                    error = earlier
                }
            }
            guard !(unsaved + problems).isEmpty else { return true }
            let more = problems.count - 2
            error = ([error].compactMap(\.self) + unsaved + problems.prefix(2) + (more > 0 ? ["And \(more) more."] : []))
                .joined(separator: "\n")
            return false
        }
    }

    @discardableResult
    func waitForPDFImport() async -> Bool { await pdfImport?.value ?? true }

    /// Publish the committed file even if the reader moved on or the saved
    /// copy disappeared. Never open a replacement as the selected edition.
    @discardableResult
    func presentImportedPDF(_ path: VaultPath, input: VaultWriter.PDFImport, reveal: Bool) -> Bool {
        indexingEdits.insert(path)
        dropResults()
        scheduleRefresh()
        guard reveal else { return true }
        do {
            let prepared = try reading.prepare(path, page: 1, imported: input)
            visit { reading.show(prepared) }
            return true
        } catch {
            report(error, action: "The PDF was saved to “\(path.value)” but couldn’t be opened.")
            return false
        }
    }

    func capture() {
        capture(selection: reader.currentSelection)
    }

    func capture(selection: PDFSelection?, confirmingWholePage: Bool = false) {
        guard !isImportingPDF else {
            error = "An import is finishing. Your selection and reason are still here. Save the passage once the import finishes."
            return
        }
        let path: VaultPath
        do {
            let passage = try reader.passage(selection: selection, confirmingWholePage: confirmingWholePage)
            path = try publisher.write {
                try writer.capture(source: passage.source, page: passage.page, quote: passage.quote,
                                   reason: captureReason, capturedWith: activeNote?.path, capturedWithID: activeNote?.metadata.id,
                                   expectedSourceBytes: passage.sourceBytes, reserving: Set(tabPaths),
                                   sampleBlindChecks: filing.sampleBlindChecks, selectionRange: passage.range)
            }
            captureReason = ""
        } catch {
            report(error, action: "Couldn’t save the passage.")
            return
        }

        let unregistered = reading.sourceID == nil ? reader.source : nil
        openNewNote(path, keepCurrentPDF: true)
        // Opening the capture parks the original tab and records its Back visit.
        if let source = unregistered, let id = reading.sourceID {
            relocateReaders(from: source, to: source, sourceID: id)
        }
    }

    /// The file and its receipt are already durable. Open it right away and wait for its
    /// first publication before offering filing. A passage from a PDF then goes to the model.
    private func openNewNote(_ path: VaultPath, keepCurrentPDF: Bool = false) {
        indexingEdits.insert(path)
        do {
            try visit { try openNote(path, keepCurrentPDF: keepCurrentPDF) }
            scheduleRefresh()
        } catch {
            report(error, action: "Saved to “\(path.value)”. Refresh the vault to update search.")
        }
    }

    private func saveEditors(_ paths: [VaultPath], continuing: Bool = false) -> Bool {
        let unsaved = paths.compactMap { path -> VaultWriter.MarkdownEdit? in
            guard let tab = tabs[path], tab.isDirty else { return nil }
            return .init(path: path, expected: tab.expected, text: tab.text)
        }
        return commitEditors(unsaved, continuing: continuing)
    }

    private func saveQueuedEditors() -> Bool {
        var succeeded = true
        for path in tabPaths {
            guard let tab = tabs[path], let text = tab.queuedSave else { continue }
            tabs[path]?.queuedSave = nil
            let edit = VaultWriter.MarkdownEdit(path: path, expected: tab.expected, text: text)
            if !commitEditors([edit], continuing: true) { succeeded = false }
        }
        return succeeded
    }

    private func showConflict(at path: VaultPath) {
        if path != activeTabPath { selectTab(path) }
        error = "“\(title(for: path))” changed on disk. Reload the file or save the draft as a copy."
    }

    private func commitEditors(_ unsaved: [VaultWriter.MarkdownEdit], continuing: Bool) -> Bool {
        guard !unsaved.isEmpty else { return true }
        do {
            try publisher.write { try writer.saveMarkdown(unsaved) }
        } catch {
            for change in unsaved { _ = updateTab(withCurrentFileAt: change.path) }
            if case VaultTransactionError.conflict(let path) = error {
                showConflict(at: path)
            } else {
                report(error, action: "Couldn’t save the draft.")
            }
            return false
        }
        for change in unsaved {
            tabs[change.path]?.didSave(change.text)
        }
        workspace?.updateDrafts(recoveryDrafts)
        if continuing, let change = unsaved.first {
            indexingEdits.insert(change.path)
            dropResults()
            if activeTabPath == change.path { suggestionAfterSave = tabID(for: change.path) }
            scheduleRefresh()
            return true
        }
        do {
            try rebuild(requestSuggestion: unsaved.contains { $0.path == activeTabPath })
        } catch {
            report(error, action: "The draft was saved. Refresh the vault to update search.")
        }
        return true
    }

    func requestRefresh() {
        reconcileRequested = true
        scheduleRefresh()
    }

    func refresh() async {
        requestRefresh()
        await refreshTask?.value
    }

    /// Once the workspace has switched vaults, a delayed PDF scan must
    /// never repair links or log a question back in the previous vault.
    func stopRefreshing() {
        running = false
        returnReading.stop()
        workspace?.detach()
        pdfImport?.cancel()
        pdfIndexTask?.cancel()
        refreshTask?.cancel()
        filing.stop()
        explanation.stop()
    }

    func waitForPDFSearch() async { await pdfIndexTask?.value }

    /// Reads started by a view cannot complete into a new tab, a later
    /// publication, an outstanding save or a different vault.
    func readPublished<T: Sendable>(_ read: @escaping @Sendable (VaultIndex) throws -> T) async throws -> T {
        let version = connectionsVersion
        let publication = listing.publicationID
        guard running, indexingEdits.isEmpty else { throw EvidenceError.stale }
        let work = Task.detached(priority: .userInitiated) { [index, gate = publisher.lock] in
            try gate.withLock {
                try Task.checkCancellation()
                guard publication == index.publicationID else { throw EvidenceError.stale }
                return try read(index)
            }
        }
        let result = await EditorRefresh.result(of: work)
        try Task.checkCancellation()
        guard running, indexingEdits.isEmpty, connectionsVersion == version,
              publication == index.publicationID else { throw EvidenceError.stale }
        return try result.get()
    }

    /// Validate every destination before touching either the draft or the
    /// mounted PDF. A page-less reference keeps the reader where it was.
    func showReviewedPlace(_ destination: ReviewedPlace) throws {
        guard running, indexingEdits.isEmpty, graph.node(at: destination.note)?.revision == destination.revision
        else { throw EvidenceError.stale }
        let target = try readTab(destination.note, expectedRevision: destination.revision)
        guard let document = target.document else { throw EvidenceError.stale }
        let range = try destination.place?.position(saved: document.markdown, tab: tabs[target.path], path: target.path)
        let ready = try reading.prepare(destination.pdf, page: destination.page ?? reader.page)
        guard ready.page.digest == destination.digest else { throw EvidenceError.stale }
        let arriving = bringing(ready, to: target.path)
        try visit {
            try activateNote(target, requestSuggestion: false, offerPassage: false)
            reading.show(arriving)
            if document.primaryCitation?.target == destination.pdf, document.primaryCitation?.pdfPage == destination.page {
                reading.citation = reading.location
            }
        }
        // A saved-passage card resumes its editor. Only an explicit jump to
        // a particular use should move the insertion point to a citation.
        if let range, !destination.resumeCapture { focusEditor(target.path, at: range) }
    }

    /// An owner gesture commits the annotation and receipt together. Leave
    /// unsaved text alone, including drafts in Quick Edit and inactive tabs.
    func changeJudgment(from: IndexedNode, to: IndexedNode, kind: NoteMetadata.ReasoningKind?,
                        claim: NSRange?) throws {
        try writeJudgment(from: from.path, to: to.path) {
            try OwnerJudgments.apply(root: root, from: from, to: to, kind: kind, claimRange: claim)
        }
    }

    func undoJudgment() throws {
        guard let undo = judgmentUndo else { throw EvidenceError.stale }
        try writeJudgment(from: undo.from, to: undo.to) {
            try undo.apply(root: root)
            return nil
        }
    }

    private func writeJudgment(from: VaultPath, to: VaultPath, _ edit: () throws -> JudgmentUndo?) throws {
        guard running, indexingEdits.isEmpty, !isImportingPDF, !isDirty(from), !isDirty(to)
        else { throw EvidenceError.stale }
        judgmentUndo = try publisher.write(edit)
        returnReading.stop()
        indexingEdits.insert(from)
        dropResults()
        scheduleRefresh()
    }

    private func indexPendingPDFs() {
        guard running, pdfIndexTask == nil else { return }
        remainingPDFs = index.pendingPDFCount
        pdfIndexWarning = nil
        guard remainingPDFs > 0 else { return }
        let lock = publisher.lock
        pdfIndexTask = Task { [weak self, index] in
            let result = await EditorRefresh.result(of: Task.detached(priority: .utility) { [weak self] in
                try index.finishPDFIndex(serializingWith: lock) { [weak self] left in
                    Task { @MainActor in
                        guard let self, self.running, self.pdfIndexTask != nil else { return }
                        self.remainingPDFs = index.pendingPDFCount
                        if left > 0 { self.librarySearch.pagesAvailable(finishing: false) }
                    }
                }
            })
            guard let self, self.running else { return }
            self.pdfIndexTask = nil
            self.remainingPDFs = index.pendingPDFCount
            self.librarySearch.pagesAvailable(finishing: true)
            self.explanation.refreshSources()
            switch result {
            case .success:
                // A just-finished import may have added another PDF.
                self.indexPendingPDFs()
            case .failure(let failure):
                self.pdfIndexWarning = "PDF search is incomplete. Refresh to retry. \(failure.localizedDescription)"
            }
        }
    }

    // All callers join the same worker. Saves arriving during a read request
    // at most one more pass, even if they arrive before the first pass starts.
    private func scheduleRefresh() {
        if isRefreshing {
            refreshAgain = true
        } else {
            refreshTask = Task { await refreshIndex() }
        }
    }

    private func refreshIndex() async {
        defer { refreshTask = nil }
        var retriedExternalChange = false
        do {
            while !Task.isCancelled {
                refreshAgain = false
                // Only an explicit refresh or activation reconciles sources.
                // An editor save must never rewrite other notes.
                if reconcileRequested {
                    reconcileRequested = false
                    let publication = index.publicationID
                    let scan = await EditorRefresh.result(of: Task.detached(priority: .userInitiated) { [moves] in
                        try moves.inspectSources()
                    })
                    // A concurrent import may be replacing the catalog.
                    // Its commit requests another pass before we use the scan.
                    if isImportingPDF { await waitForPDFImport() }
                    guard !Task.isCancelled else { return }
                    // A Save or explicit move can finish during a long scan.
                    // Discard the old observations and protect today's drafts.
                    if refreshAgain || index.publicationID != publication {
                        reconcileRequested = true
                        continue
                    }
                    if let scan = try scan.get() {
                        sourceQuestions = try publisher.write { try scan.reconcile(protecting: drafts) }
                    } else {
                        sourceQuestions = []
                    }
                }
                let saved = tabs.compactMapValues { $0.parsed == nil ? $0.expected : nil }
                let result = await publisher.prepare(listing, index: index, moves: moves, root: root,
                                                     saved: saved, active: activeTabPath)
                guard !Task.isCancelled else { return }
                // A second Save may have committed bytes while this pass was
                // sorting, even if its own index update hasn't started yet.
                guard !refreshAgain, let result else { continue }
                let next = try result.get()
                if next.listing.publicationID != index.publicationID { continue }
                do {
                    try rebuild(prepared: next.listing, editor: next)
                } catch is EditorRefresh.Superseded where !retriedExternalChange {
                    retriedExternalChange = true
                    continue
                }
                let committed = indexingEdits
                indexingEdits.removeAll()
                if let path = activeTabPath, committed.contains(path), let tab = tabs[path], !tab.isDirty {
                    prepareFiling(requestSuggestion: tab.id == suggestionAfterSave)
                }
                suggestionAfterSave = nil
                return
            }
        } catch {
            suggestionAfterSave = nil
            let imports = pendingPDFs
            if imports.isEmpty {
                report(error, action: indexingEdits.isEmpty ? "Couldn’t refresh the vault." :
                       "The draft was saved. Refresh the vault to update search.")
            } else {
                let saved = if imports.count < indexingEdits.count {
                    "PDF and note changes were saved."
                } else {
                    imports.count == 1 ? "The PDF was saved." : "The PDFs were saved."
                }
                report(error, action: "\(saved) Refresh the vault to update search and links.")
            }
        }
    }

    private func rebuild(keeping location: ReaderLocation? = nil, prepared: WorkspaceListing? = nil,
                         editor: EditorRefresh? = nil, requestSuggestion: Bool = false) throws {
        let imports = pendingPDFs
        if let editor {
            // PDF links depend on path membership. Check for removals and
            // renames since the scan without reading each book again.
            for path in imports {
                let actual = try files.resolvedPath(at: path)
                let indexed = editor.listing.graph.node(at: actual ?? path)?.path
                guard indexed == actual else { throw EditorRefresh.Superseded(path: path) }
            }
        }
        let checked = try editor?.checkedNotes(tabPaths) { path, candidate in
            try? loadCurrentNote(at: path, prepared: candidate)
        }
        var currentNote: NoteDocument?
        for path in tabPaths {
            let note = if let checked { checked[path] } else { try? loadCurrentNote(at: path) }
            reconcileTab(at: path, with: note)
            if path == activeTabPath { currentNote = note }
        }
        let next = try prepared ?? publisher.refresh(listing, index: index)
        // The searches offer folders to choose from.
        let sameFolders = next.fileTree.hasFolders(listing.fileTree.folders)
        if next.publicationID == nil || next.publicationID != listing.publicationID
            || !sameFolders {
            listing = next
            librarySearch.invalidate()
        } else if librarySearch.failed {
            librarySearch.invalidate()
        }
        explanation.refreshSources()
        let folders = fileTree.folders
        indexPendingPDFs()
        registerReasons()
        let previousNote = activeNote
        candidateFolders = VaultMoves.filingFolders(in: folders)
        let history = try editor?.history ?? moves.workspaceHistory()
        judgments = editor?.judgments ?? (try? OwnerJudgments(root: root))
        if let judgmentUndo, judgments?.canUndo(judgmentUndo, in: graph) != true {
            self.judgmentUndo = nil
        }
        self.history = history
        recentActivity = history.recentActivity
        historyNoteIDs = history.noteIDs
        filing.updateHistory(history)
        if activeTabPath != nil {
            activeNote = currentNote
            // The app refreshes whenever it comes to the front.
            let unchanged = sameFolders && sameNote(previousNote, activeNote) && connectionsSource.map { source in
                source.publication == listing.publicationID && judgments?.isSame(as: source.judgments) == true
                    && source.history.isSame(as: history) && (try? moves.isCurrent(history)) == true
            } == true
            try loadConnections(for: activeNote, prepared: editor?.details, keepingResults: unchanged)
            // A source that couldn't be read is checked again on the worker.
            if requestSuggestion || !sameNote(previousNote, activeNote) || filing.review?.issue == .unreadableSource
                || filing.review?.canRetain(in: graph, allFolders: folders, history: history) != true {
                prepareFiling(requestSuggestion: requestSuggestion)
            }
        }
        if let location {
            let previous = reading.placement
            restoreReader(ReaderPlacement(location: location, citation: reading.citation,
                                          edition: previous?.edition, selection: previous?.selection))
        } else if let placement = reading.placement {
            let missingDraft = currentNote == nil && hasEditorDraft
            restoreReader(missingDraft ? placement : refreshCitationPlacement(placement, for: currentNote))
        }
    }

    func discover(_ request: DiscoveryRequest, for note: VaultPath, parent: UUID? = nil) async throws -> DiscoveryPresentation {
        try await readDiscovery(for: note, source: request.via?.path) { [suggestionHistory] in
            try suggestionHistory.prepare(request, for: note, parent: parent)
        }
    }

    func conceptChoices(for note: VaultPath, focus: String?) async throws -> ConceptChoices {
        try await readDiscovery(for: note) { [index] in
            try index.conceptChoices(for: note, focus: focus)
        }
    }

    func compareSearches(for note: VaultPath, focus: String?, input: AlternativeInput,
                         mode: AlternativeMode) async throws -> SearchComparison {
        try await readDiscovery(for: note, source: input.source?.path) { [suggestionHistory] in
            try suggestionHistory.prepareComparison(for: note, focus: focus, input: input, mode: mode)
        }
    }

    private func readDiscovery<T: Sendable>(for note: VaultPath, source: VaultPath? = nil,
                                            _ read: @escaping @Sendable () throws -> T) async throws -> T {
        let version = resultsVersion
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard resultsVersion == version, indexingEdits.isEmpty, activeNote?.path == note, !isDirty(note),
                  source.map({ !isDirty($0) }) ?? true else { throw EvidenceError.stale }
        }
        try checkCurrent()
        let task = Task.detached(priority: .userInitiated, operation: read)
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try checkCurrent()
            // The log decides what a search may show. If this one read another log
            // than the last refresh, the next refresh has to drop it.
            if let history, (try? moves.isCurrent(history)) != true { connectionsSource = nil }
            return result
        } catch {
            // Neither may an error outlive the next refresh.
            if !(error is CancellationError) { connectionsSource = nil }
            throw error
        }
    }

    func relationshipEvidence(for path: VaultPath) throws -> RelationshipEvidence {
        guard activeNote?.path == path, !isDirty(path), indexingEdits.isEmpty else { throw EvidenceError.stale }
        return try index.relationshipEvidence(around: path, limit: 100, maxBytes: 32_768)
    }

    private func matchesSource(_ target: VaultPath, mounted source: VaultPath) -> Bool {
        if target == source { return true }
        guard target.value.caseInsensitiveCompare(source.value) == .orderedSame else { return false }
        return (try? files.resolvedPath(at: target)) == source
    }

    /// Verify the actual edition mounted in the reader, even if a restored
    /// tab has scrolled away from the captured page. Never index a draft.
    var quotePage: Int? {
        guard let note = activeNote, note.metadata.isPassage, !isDirty(note.path),
              let citation = note.primaryCitation, let source = reader.source,
              matchesSource(citation.target, mounted: source)
        else { return nil }
        return citation.pdfPage
    }

    func verifyCurrentQuote() async throws -> QuoteEvidence? {
        guard let note = activeNote, let page = quotePage,
              let source = reader.source, let digest = reader.digest else { return nil }
        let version = connectionsVersion
        let mount = reader.mountID
        let text = reader.selectableText(on: page)
        let job = Task.detached(priority: .userInitiated) { [index, sourceID = reading.sourceID] in
            try Task.checkCancellation()
            return try index.verifyQuote(in: note, source: source, sourceID: sourceID,
                                         digest: digest, page: page, text: text)
        }
        let evidence = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
        guard version == connectionsVersion, activeNote?.path == note.path, !isDirty(note.path),
              reader.mountID == mount, reader.source == source, reader.digest == digest else { throw CancellationError() }
        return evidence
    }

    func searchCoverage(for source: VaultPath) async throws -> VaultIndex.PDFCoverage? {
        let task = Task.detached(priority: .utility) { [index] in
            try Task.checkCancellation()
            return try index.pdfCoverage(for: source)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func openMatch(_ match: RelatedNote) -> Bool {
        guard indexingEdits.isEmpty, let node = graph.node(at: match.path), node.revision == match.revision,
              node.source == match.source, node.page == match.page,
              activeNote?.path == match.anchor, !isDirty(match.anchor), !isDirty(match.path),
              match.witness.map({ !isDirty($0.path) }) ?? true,
              match.contribution?.source.map({ !isDirty($0.path) }) ?? true else {
            error = EvidenceError.stale.localizedDescription
            return false
        }
        do {
            try index.validateMatch(match)
            return openSearchResult(node, at: match.location)
        } catch {
            report(error, action: "Couldn’t open the match.")
            return false
        }
    }

    func linkDraft(_ match: RelatedNote) -> String? {
        guard indexingEdits.isEmpty, let note = activeNote, !hasEditorDraft, !isDirty(match.path),
              match.witness.map({ !isDirty($0.path) }) ?? true,
              match.contribution?.source.map({ !isDirty($0.path) }) ?? true else {
            error = "Save the notes before adding the link."
            return nil
        }
        do {
            return try index.draftLink(to: match, in: note)
        } catch {
            report(error, action: "Couldn’t add the link.")
            return nil
        }
    }

    private func dropResults() {
        connectionsVersion = UUID()
        resultsVersion = UUID()
    }

    private func loadConnections(for document: NoteDocument?, prepared: EditorRefresh.Details? = nil,
                                 keepingResults: Bool = false) throws {
        // Discard suggestions when the index or privacy policy may have changed,
        // even if the active note still has the same path.
        if keepingResults { connectionsVersion = UUID() } else { dropResults() }
        connectionsSource = nil
        returnReading.stop()
        do {
            let details = try document.map { note in
                if let prepared, prepared.path == note.path { return prepared }
                return try EditorRefresh.Details(note.path, index: index, listing: listing)
            }
            connections = details?.connections ?? []
            linkIssues = details?.issues ?? []
            if let publication = listing.publicationID, let history, let judgments {
                connectionsSource = (publication, history, judgments)
            }
        } catch {
            // The editor may already display the new note. Never leave the previous
            // note’s actions or a late model response attached to this tab.
            connections = []
            linkIssues = []
            resultsVersion = UUID()
            filing.clear()
            throw error
        }
    }

    private func sameNote(_ before: NoteDocument?, _ after: NoteDocument?) -> Bool {
        guard let before, let after else { return before == nil && after == nil }
        return before.path == after.path && before.markdown.utf8.elementsEqual(after.markdown.utf8)
    }

    private func destination(of path: VaultPath, in folder: VaultPath) -> VaultPath {
        VaultPath(folder.value + "/" + path.name)!
    }

    private func canRelocateTab(from original: VaultPath, to destination: VaultPath) -> Bool {
        guard let problem = relocationProblem(from: original, to: destination) else { return true }
        error = problem
        return false
    }

    private func relocationProblem(from original: VaultPath, to destination: VaultPath) -> String? {
        guard !isDirty(original), !isDirty(destination) else {
            return "Save or close the draft for “\(title(for: isDirty(original) ? original : destination))” first."
        }
        guard original == destination || tabs[destination] == nil else {
            return "Close the tab for “\(destination.value)” first."
        }
        return nil
    }

    private func showMovedNote(from original: VaultPath, to destination: VaultPath, successMessage: String) {
        if original != destination, let tab = tabs.removeValue(forKey: original) {
            tabs[destination] = tab
            if let position = tabPaths.firstIndex(of: original) { tabPaths[position] = destination }
            if activeTabPath == original { activeTabPath = destination }
        }
        do {
            let previous = graph.node(at: original)
            try rebuild()
            workspace?.graphMemory.relocate(from: previous, to: graph.node(at: destination))
        } catch {
            report(error, action: "\(successMessage) Refresh the vault to update search.")
        }
    }

    private func prepareFiling(requestSuggestion: Bool) {
        if requestSuggestion { filing.expectSuggestion(for: activeNote) }
        guard requiresFilingReview, !hasEditorDraft, let note = activeNote, !indexingEdits.contains(note.path) else {
            filing.clear()
            return
        }
        filing.prepare(note) { [weak self] error in
            self?.report(error, action: "Couldn’t prepare this note for filing.")
        }
    }

    private func loadCurrentNote(at path: VaultPath, prepared: NoteDocument? = nil) throws -> NoteDocument? {
        let (actual, current) = try files.readEntry(at: path)
        guard let bytes = current, actual.value.utf8.elementsEqual(path.value.utf8) else { return nil }
        return try parsedNote(at: path, bytes: bytes, prepared: prepared)
    }

    private func parsedNote(at path: VaultPath, bytes: Data, prepared: NoteDocument? = nil) throws -> NoteDocument {
        if let parsed = prepared ?? tabs[path]?.parsed,
           parsed.path.value.utf8.elementsEqual(path.value.utf8),
           Data(parsed.markdown.utf8) == bytes { return parsed }
        return try NoteDocument(path: path, bytes: bytes)
    }

    private func updateTab(withCurrentFileAt path: VaultPath) -> NoteDocument? {
        let document = try? loadCurrentNote(at: path)
        reconcileTab(at: path, with: document)
        return document
    }

    private func reconcileTab(at path: VaultPath, with document: NoteDocument?) {
        guard let old = tabs[path] else { return }
        if let updated = old.update(from: document) {
            tabs[path] = updated
            // A missing file can turn the tab into the only remaining copy.
            if old.isDirty != updated.isDirty { draftChanged() }
        }

        // Explicit Reload may have already adopted the new bytes. Keep Find
        // on a conflicting draft until the owner actually reloads it.
        guard let writing = workspace?.writing, let document, !old.isDirty else { return }
        let editor = writing.detached == old.id ? writing.quick : writing.main
        guard let search = editor.navigation, search.tab == old.id,
              !search.projection.source.sameUTF8(document.markdown) else { return }
        let projection = MarkdownProjection(MarkdownSyntax(document), sourceMode: search.sourceMode)
        editor.navigation = NoteNavigation(tab: old.id, projection: projection,
                                           sourceMode: search.sourceMode, caret: search.caret)
    }

    /// Load a linked note into the usual tab store without selecting it.
    /// The reader's current draft, page and filing state stay in place.
    func tabForQuickEdit(_ requested: VaultPath) -> UUID? {
        do {
            let (path, document) = try readTab(requested)
            let isNew = tabs[path] == nil
            storeTab(at: path, document: document)
            if isNew { tabs[path]?.reader = citationPlacement(for: document) }
            return tabs[path]?.id
        } catch {
            report(error, action: "Couldn’t open “\(title(for: requested))” in Quick Edit.")
            return nil
        }
    }

    private typealias TabRead = (path: VaultPath, document: NoteDocument?)

    private func readTab(_ requested: VaultPath, expectedRevision: String? = nil) throws -> TabRead {
        guard requested.name.lowercased().hasSuffix(".md"),
              requested.value.split(separator: "/").allSatisfy({ !$0.hasPrefix(".") }) else {
            throw ReaderError.missingFile(requested)
        }
        if expectedRevision == nil, tabs[requested] != nil {
            return (requested, try? loadCurrentNote(at: requested))
        }
        let (path, bytes) = try files.readEntry(at: requested)
        guard let bytes else { throw ReaderError.missingFile(requested) }
        if let expectedRevision {
            guard path.value.utf8.elementsEqual(requested.value.utf8),
                  SourceObservation(path: path, bytes: bytes).sha256 == expectedRevision
            else { throw EvidenceError.stale }
        }
        return (path, try parsedNote(at: path, bytes: bytes))
    }

    private func storeTab(at path: VaultPath, document: NoteDocument?) {
        if tabs[path] != nil {
            reconcileTab(at: path, with: document)
        } else if let document {
            tabs[path] = EditorTab(note: document)
            tabPaths.append(path)
        }
    }

    private func activateNote(_ target: TabRead, requestSuggestion: Bool = true, offerPassage: Bool = true) throws {
        let (path, document) = target
        // A failed lookup must leave the current note in place. A newly
        // saved capture or the neighbor of a closed tab still needs to open
        // when there is no previous editor to keep.
        let details: EditorRefresh.Details?
        if activeTabPath != nil, !indexingEdits.contains(path), document != nil {
            details = try EditorRefresh.Details(path, index: index, listing: listing)
        } else {
            details = nil
        }
        let previousNote = activeNote
        let changedTab = activeTabPath != path
        storeTab(at: path, document: document)
        // Most switches between notes have no reader. Don't invalidate every
        // open editor by writing nil over an already empty placement.
        if changedTab, let oldPath = activeTabPath, reading.location != nil || tabs[oldPath]?.reader != nil {
            tabs[oldPath]?.reader = reading.placement
        }
        activeTabPath = path
        activeNote = document
        leftInInbox = nil
        let isOpening = changedTab || !sameNote(previousNote, document)
        // The index can still be missing this note. The model is then asked once the note is published.
        if isOpening { filing.expectSuggestion(for: requestSuggestion ? document : nil) }
        do {
            try loadConnections(for: document, prepared: details)
        } catch {
            if changedTab { restoreReader(nil) }
            throw error
        }
        if isOpening { prepareFiling(requestSuggestion: false) }
        if running && changedTab && offerPassage { returnReading.begin(in: self) }
    }

    /// An open tab brings its own selection. A new one keeps what is selected on the page.
    private func bringing(_ destination: WorkspaceReader.Prepared, to path: VaultPath) -> WorkspaceReader.Prepared {
        guard path != activeTabPath, let tab = tabs[path] else { return destination }
        return reading.returning(destination, to: tab.reader)
    }

    private func openNote(_ requested: VaultPath, keepCurrentPDF: Bool = false, requestSuggestion: Bool = true,
                          searchResult: IndexedNode? = nil, location: PassageLocation? = nil) throws {
        // A failed jump from Search must leave the current draft and reader
        // in place, even when the indexed note still has the expected bytes.
        let destination: WorkspaceReader.Prepared?
        if let page = location?.page {
            destination = try reading.prepare(page.source, page: page.number)
        } else if location == nil, let source = searchResult?.source, let page = searchResult?.page {
            destination = try reading.prepare(source, page: page)
        } else {
            destination = nil
        }
        let previousPDF = reading.placement
        let (path, document) = try readTab(requested, expectedRevision: searchResult?.revision)
        let isNew = tabs[path] == nil
        let changedTab = activeTabPath != path
        let arriving = destination.map { bringing($0, to: path) }
        try activateNote((path, document), requestSuggestion: requestSuggestion)
        if location != nil && arriving == nil {
            // A paragraph without a citation must not inherit the note's first
            // PDF link, a parked reader, or an adjacent paragraph's page.
            restoreReader(nil, switchingTabs: true)
        } else if let arriving {
            // The index can identify a surviving citation even when an earlier link is broken.
            // Keep the advertised page and PDF identity with this tab for subsequent resumes.
            reading.show(arriving)
            if searchResult?.source == reader.source && searchResult?.page == reader.page {
                reading.citation = reading.location
            }
        } else if isNew {
            let citation = citationPlacement(for: document)
            let inherited = previousPDF.flatMap { $0.citation == nil ? $0 : nil }
            let placement: ReaderPlacement?
            if keepCurrentPDF, let previousPDF {
                placement = ReaderPlacement(location: previousPDF.location, citation: citation?.citation,
                                            edition: previousPDF.edition, selection: previousPDF.selection)
            } else {
                placement = citation ?? inherited
            }
            restoreReader(placement, fallbackToFirstPage: false, switchingTabs: true)
        } else if changedTab {
            let placement = tabs[path]?.reader
            restoreReader(isDirty(path) ? placement : refreshCitationPlacement(placement, for: document), switchingTabs: true)
        } else if let previousPDF, quotePage != nil {
            // Reopening the already selected capture must also check for an
            // externally replaced book. Unchanged mounts use the stamp path.
            restoreReader(previousPDF, switchingTabs: true)
        }
    }

    func primaryCitation(for document: NoteDocument?) -> NoteLink? {
        guard let document else { return nil }
        // Prefer the same surviving citation as search. A saved path may use a spelling
        // that the filesystem resolves to a differently cased indexed source.
        let indexed = graph.node(at: document.path)?.source
        return document.primaryCitation { path in
            if graph.node(at: path)?.kind == .source { return true }
            guard let indexed, path.value.caseInsensitiveCompare(indexed.value) == .orderedSame else { return false }
            return (try? files.resolvedPath(at: path)) == indexed
        } ?? document.primaryCitation
    }

    private func citationPlacement(for document: NoteDocument?) -> ReaderPlacement? {
        reading.citationPlacement(for: primaryCitation(for: document))
    }

    private func refreshCitationPlacement(_ placement: ReaderPlacement?, for document: NoteDocument?) -> ReaderPlacement? {
        guard let placement, let oldCitation = placement.citation else { return placement }
        guard let citation = citationPlacement(for: document) else { return nil }
        let newCitation = citation.location
        let sameSource = oldCitation.path == newCitation.path
            || (oldCitation.sourceID != nil && oldCitation.sourceID == newCitation.sourceID)
        if sameSource && oldCitation.page == newCitation.page {
            return ReaderPlacement(location: placement.location, citation: newCitation, edition: placement.edition,
                                   selection: placement.selection)
        }
        // An import can resolve a link earlier in the note. A surviving
        // citation keeps its place in the reader, dormant tabs and Back.
        if graph.node(at: oldCitation.path)?.kind == .source,
           document?.links.contains(where: { $0.target == oldCitation.path && $0.pdfPage == oldCitation.page }) == true {
            return ReaderPlacement(location: placement.location, citation: nil, edition: placement.edition,
                                   selection: placement.selection)
        }
        return citation
    }

    private func restoreReader(_ placement: ReaderPlacement?, fallbackToFirstPage: Bool = true, switchingTabs: Bool = false) {
        do {
            let rechecking: Bool
            if switchingTabs, let placement, let note = activeNote, note.metadata.isPassage,
               !isDirty(note.path), let citation = primaryCitation(for: note) {
                rechecking = matchesSource(citation.target, mounted: placement.location.path)
            } else {
                rechecking = false
            }
            try reading.restore(placement, fallbackToFirstPage: fallbackToFirstPage, switchingTabs: switchingTabs,
                                recheckingCapture: rechecking)
            // Drafts skip quote verification, but the mounted editions are still comparable.
            if !switchingTabs, let previous = placement?.edition, let current = reader.digest, previous != current,
               let note = activeNote, note.metadata.isPassage, isDirty(note.path),
               let citation = primaryCitation(for: note), let source = reader.source,
               matchesSource(citation.target, mounted: source) {
                error = "The PDF changed on disk. Check the passage against the new PDF before saving."
            }
        } catch {
            report(error, action: "Couldn’t open the PDF.")
        }
    }

    private func report(_ detail: any Error, action: String) {
        error = Self.message(for: detail, action: action)
    }

    private static func message(for detail: any Error, action: String) -> String {
        let message: String
        switch detail {
        case is DecodingError:
            message = "A stored record couldn’t be read. Choose File → Inspect Recovery Files to check the vault."
        default:
            message = detail.localizedDescription
        }
        return "\(action) \(message)"
    }
}
